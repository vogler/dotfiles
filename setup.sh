#!/bin/bash
set -euo pipefail # exit on error, error on undef var, error on any fail in pipe (not just last cmd); add -x to print each cmd; see https://gist.github.com/mohanpedala/1e2ff5661761d3abd0385e8223e16425

trap 'echo "ERROR: $BASH_SOURCE:$LINENO $BASH_COMMAND" >&2' ERR

echo "This will setup my basic environment for macOS or Linux."
echo "Possible arguments for extended setup: linuxbrew latex smart-home ocaml"
# https://github.com/charmbracelet/gum - nice, but would need to install package first...
# mods=$(gum choose --no-limit base linuxbrew latex smart-home ocaml)

# Env vars to limit what gets installed (configs are always linked):
INSTALL=${INSTALL:-1} # INSTALL=0: don't install anything (skip install/*, wakatime.sh)
SSH=${SSH:-0}         # SSH=1: dev box used via SSH: only install lines marked with `SSH=1` in install/macos/brew.sh (bottles only), skip the rest of install/*
full_install(){ [ "$INSTALL" == 1 ] && [ "$SSH" == 0 ]; }

# Ask for the administrator password upfront. From https://mths.be/macos
sudo -v

# Keep-alive: update existing `sudo` time stamp until `.macos` has finished
while true; do sudo -n true; sleep 60; kill -0 "$$" || exit; done 2>/dev/null &

date

has(){ # check if a command is available
  hash "$1" 2>/dev/null
}

git-get(){ # as git clone, but skip instead of fail if target exists # TODO update if exists? lockfile for commit?
  [ ! -d "$2" ] && git clone $1 $2 || true
}

lnsf(){ # make a symbolic link in home to dotfiles, create directories if needed
  d=$(dirname "$@")
  mkdir -p ~/"$d"
  ln -sfn `pwd`/"$@" ~/"$@" # -n: replace existing link to a dir instead of creating a link inside it
}

echo_bold(){ echo -e '\033[1;32m'"$1"'\033[0m'; } # should be bold green, but is bold white. green somehow only works with 0 (regular) instead of 1 (bold).

config=~/.config # local config for Linux, overwritten below for macOS

# install system packages
if [ "$(uname)" == "Darwin" ]; then
  echo_bold ">> [Running macOS]"
  config=~/Library/Application\ Support

  if ! has git; then # TODO check if this really does not exist; think I could execute `git` but it would then install the Command Line Tools
    echo_bold ">> install Command Line Tools of Xcode" # git, make, clang, gperf, m4, perl, svn, size, strip, strings, libtool, cpp, what...
    xcode-select --install; echo "Press Enter when installed to continue."; read # TODO get rid of read and wait instead for it to finish or don't do anything if already installed
  fi

  [[ -f /opt/homebrew/bin/brew ]] && eval "$(/opt/homebrew/bin/brew shellenv)"
  if [ "$INSTALL" == 1 ] && ! has brew; then
    echo_bold ">> Install homebrew"
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
    [[ $(uname -m) == "arm64" ]] && eval "$(/opt/homebrew/bin/brew shellenv)"
  fi

  if [ "$INSTALL" == 0 ]; then
    echo_bold ">> INSTALL=0: skip brew install, defaults, dock"
  elif [ "$SSH" == 1 ]; then
    echo_bold ">> SSH=1: brew install lines marked with SSH=1 (only bottles, no compiling)"
    brew(){ [ "$1" == install ] && set -- install --force-bottle "${@:2}"; command brew "$@"; }
    brew_failed=""
    while read -r line; do
      eval "$line" </dev/null || brew_failed+="$line"$'\n' # </dev/null: otherwise commands may consume the rest of the lines
    done < <(grep -E '^\s*SSH=1 ' install/macos/brew.sh)
    unset -f brew
  else
    echo_bold ">> brew install ..."
    source install/macos/brew.sh $*

    echo_bold ">> set defaults"
    # can't change settings before installing an application! e.g. 'Couldn't find an application named "Skim"; defaults unchanged'
    source install/macos/defaults.sh # TODO sourcing this seems not enough, after execute afterwards the defaults were set

    echo_bold ">> remove/add apps in dock"
    source install/macos/dock.sh
  fi

  if [ ! -d ~/.ssh ]; then # only generate if it was not copied before
    echo_bold ">> generate ssh key for this machine and copy it to rpi3/rpi4"
    ssh-keygen -t ed25519
    ssh-add -AK ~/.ssh/id_ed25519 # https://apple.stackexchange.com/a/250572
    ln -sf `pwd`/.ssh/config ~/.ssh/config
    ssh-copy-id pi@rpi3
    ssh-copy-id pi@rpi4
  fi

  echo_bold ">> link vscode config"
  cd macos
  lnsf Library/Application\ Support/Code/User/settings.json
  lnsf Library/Application\ Support/Code/User/keybindings.json
  lnsf .hammerspoon/init.lua
  lnsf .hammerspoon/Spoons
  cd ..
elif has apt; then
  echo_bold ">> [Running apt-based Linux]" # current setup only for RPi or server (both via ssh)

  # Set time zone for local time
  sudo timedatectl set-timezone Europe/Berlin

  echo_bold ">> apt install ..."
  [ "$INSTALL" == 0 ] || source install/apt.sh $*

  # only has binary packages for x86_64, https://docs.brew.sh/Homebrew-on-Linux#arm
  if [[ "$*" == *linuxbrew* ]] && [ "$INSTALL" == 1 ] && ! has brew && [ "$(uname -m)" == "x86_64" ]; then
    echo ">> Install linuxbrew"
    CI=1 sh -c "$(curl -fsSL https://raw.githubusercontent.com/Linuxbrew/install/master/install.sh)"
    eval $(/home/linuxbrew/.linuxbrew/bin/brew shellenv)
    brew tap git-time-metric/gtm
    brew install gtm
  fi
else
  echo "Unsupported system! I can only install packages for macOS or Linux with apt."
  exit
fi

# ocaml/opam
if [[ "$*" == *ocaml* ]]; then
  if ! has opam; then
    echo | sh <(curl -sL https://raw.githubusercontent.com/ocaml/opam/master/shell/install.sh)
    # don't use sandboxing/bubblewrap in WSL because it fails: https://github.com/ocaml/opam/issues/3505
    if [[ $(uname -r) =~ Microsoft$ ]]; then
      opam init -y -a --disable-sandboxing
      # there is no --disable-sandboxing for `opam install`, so we need to change the config... see https://github.com/ocaml/opam-repository/issues/12050#issuecomment-393478072
      sed -i -E '/wrap-|sandbox.sh/d' ~/.opam/config
    else
      opam init -y -a
    fi
    opam install -y utop
  fi
fi

# global packages for npm, uv and gh extensions
if full_install; then
  source install/extras.sh
fi

# python/pipx
mkdir -p "$config/ptpython" # not .config on macOS...
# ln -sf {`pwd`,~}/.config/ptpython/config.py
ln -sf `pwd`/.config/ptpython/config.py "$config/ptpython"

# TODO this needs to be rethought
# echo_bold ">> Link *.symlink"
# source install/link.sh $*
ln -sf `pwd`/.dir_colors ~
ln -sf `pwd`/.shellcheckrc ~

# git
ln -sf `pwd`/.gitconfig ~
# no branching in .gitconfig -> set OS-specific config via commands:
[ "$(uname)" == "Darwin" ] && has git-credential-manager && sudo git credential-manager configure --system # sudo git config --system --replace-all credential.helper osxkeychain
# [ "$(uname)" == "Linux" ] && sudo git config --system --replace-all credential.helper 'cache --timeout=604800' # keep in memory for 7 days
[ "$(uname)" == "Linux" ] && sudo git config --system --replace-all credential.helper store # plain-text in ~/.git-credentials ! --global instead of --system sets it in ~/.gitconfig
ln -sf `pwd`/.gitignore_global ~
# sudo install install/repos/gitwatch/gitwatch.sh /usr/local/bin/gitwatch # installed via brew
mkdir -p "$config/lazygit" && ln -sf {`pwd`/.config,"$config"}/lazygit/config.yml
mkdir -p ~/.config/gdu && ln -sf `pwd`/.config/gdu/gdu.yaml ~/.config/gdu/gdu.yaml
mkdir -p "$config/tuios" && ln -sf {`pwd`/.config,"$config"}/tuios/config.toml
# rex: always reads ~/.config/rex on macOS; install launchd caffeinate watcher when rex is present
mkdir -p ~/.config/rex
ln -sf `pwd`/.config/rex/caffeinate.lua ~/.config/rex/caffeinate.lua
ln -sf `pwd`/.config/rex/caffeinate-daemon.sh ~/.config/rex/caffeinate-daemon.sh
ln -sf `pwd`/.config/rex/agy-session-start.sh ~/.config/rex/agy-session-start.sh
if [ "$(uname)" == "Darwin" ] && has rex; then
  mkdir -p ~/Library/LaunchAgents ~/Library/Logs
  sed "s|__HOME__|$HOME|g" `pwd`/macos/Library/LaunchAgents/local.rex-caffeinate.plist.template > ~/Library/LaunchAgents/local.rex-caffeinate.plist
  launchctl bootout "gui/$(id -u)/local.rex-caffeinate" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/local.rex-caffeinate.plist
fi
# claude code: merge portable settings instead of symlinking, since tuios/herdr/orca add machine-specific hooks/statusLine to ~/.claude/settings.json
if has jq; then
  merge_json(){ [ -s "$1" ] || echo '{}' > "$1"; jq -s '.[0] * .[1]' "$1" - > "$1.tmp" && mv -f "$1.tmp" "$1"; }
  mkdir -p ~/.claude
  merge_json ~/.claude/settings.json < .claude/settings.json
  echo '{"hasCompletedOnboarding": true}' | merge_json ~/.claude.json # skip theme picker on first start
fi

# gemini / antigravity + shared agent skills
mkdir -p ~/.gemini/config ~/.gemini/antigravity-cli ~/.agents/skills
ln -sf `pwd`/.gemini/GEMINI.md ~/.gemini/GEMINI.md
ln -sf `pwd`/.gemini/antigravity-cli/title.sh ~/.gemini/antigravity-cli/title.sh
if has jq; then
  merge_json ~/.gemini/config/hooks.json < .gemini/config/hooks.json
fi
if has bun && [ -f .gemini/antigravity-cli/settings.json ]; then
  bun bin/agy-settings.ts merge .gemini/antigravity-cli/settings.json
fi
# agy discovers global skills in ~/.gemini/config/skills; migrate any existing ones and symlink to shared ~/.agents/skills
if [ -d ~/.gemini/config/skills ] && [ ! -L ~/.gemini/config/skills ]; then
  mv ~/.gemini/config/skills/* ~/.agents/skills/ 2>/dev/null || true
  rmdir ~/.gemini/config/skills
fi
ln -sfn ../../.agents/skills ~/.gemini/config/skills
# link custom skills tracked in dotfiles
for skill_src in "$(pwd)"/.agents/skills/*/; do
  if [ -d "$skill_src" ]; then
    ln -sfn "${skill_src%/}" ~/.agents/skills/"$(basename "$skill_src")"
  fi
done
# link skills bundled in global npm packages so npm updates keep them in sync
if has npm; then
  npm_root=$(npm root -g)
  for skill_src in \
    "$npm_root/chrome-devtools-mcp/skills/chrome-devtools-cli" \
    "$npm_root/@playwright/cli/skills/playwright-cli"; do
    if [ -d "$skill_src" ]; then
      ln -sfn "$skill_src" ~/.agents/skills/"$(basename "$skill_src")"
    fi
  done
fi

# local scripts
mkdir -p ~/.local/bin && ln -sfn `pwd`/bin/dl/mega/MegaDownload.sh ~/.local/bin/MegaDownload.sh

# zsh: fork of https://github.com/sorin-ionescu/prezto
echo_bold ">> Get submodules"
echo_bold ">> zsh: clone fork of prezto to ~/.zprezto"
git-get https://github.com/vogler/prezto ~/.zprezto
git -C ~/.zprezto submodule update --init --recursive
echo_bold ">> zsh: link config"
cat <<EOT | zsh
setopt EXTENDED_GLOB
for rcfile in "\${ZDOTDIR:-\$HOME}"/.zprezto/runcoms/^README.md(.N); do
  ln -sf "\$rcfile" "\${ZDOTDIR:-$HOME}/.\${rcfile:t}"
done
EOT
if [ $SHELL != "/bin/zsh" ]; then
    echo_bold ">> Set zsh as default shell"
    chsh -s /bin/zsh
fi
# unlink .zlogout since it prints a useless message to stderr which makes Terminal.app not close a tab on ^d but only show this message without a prompt due to the default setting 'Profiles > Shell > Close if the shell exited cleanly'
rm -f ~/.zlogout
# prompt for prezto: https://github.com/romkatv/powerlevel10k
ln -sf `pwd`/.p10k.zsh ~

# tmux
ln -sf `pwd`/.tmux.conf ~
echo_bold ">> Install Tmux Plugin Manager"
git-get https://github.com/tmux-plugins/tpm ~/.tmux/plugins/tpm
echo_bold ">> Install Tmux plugins"
# `tmux source-file` fails if not in tmux with 'no server running on /private/tmp/tmux-501/default'
if ! has tmux; then
  echo "tmux not installed, skip"
elif { [ "$TERM" = "screen" ] && [ -n "$TMUX" ]; } then
  tmux source-file ~/.tmux.conf # need to reload config before tpm can install plugins
  ~/.tmux/plugins/tpm/bin/install_plugins
else
  tmux new-session -d -s tpm_install ~/.tmux/plugins/tpm/bin/install_plugins
fi

# vim
echo_bold ">> Link vim"
# ln -sf `pwd`/.vimrc ~
# mkdir -p ~/.config/nvim
# ln -sf `pwd`/.config/nvim/init.vim ~/.config/nvim/
git-get https://github.com/vogler/config-nvim-astro ~/.config/nvim-astro/
[ -L ~/.config/nvim ] || rm -rf ~/.config/nvim
ln -sf ~/.config/nvim-astro ~/.config/nvim
mkdir -p ~/.vim/{swap,backup,undo} # otherwise https://github.com/tpope/vim-sensible puts the files in the current directory
echo_bold ">> Install vim-plug"
curl -fLo ~/.vim/autoload/plug.vim --create-dirs https://raw.githubusercontent.com/junegunn/vim-plug/master/plug.vim
echo_bold ">> Install vim plugins"
if has nvim; then
  nvim +PlugInstall +qall
  nvim +CocUpdateSync +qall
fi

# vim already asks for the WakaTime API-key, but still need pip package for zsh integration
if full_install; then
  source wakatime.sh
fi

if [[ "$*" == *smart-home* ]]; then
  # this is done in install/apt.sh for rpi3 and rpi4
  echo
fi

date
echo_bold ">> Done"
[ -z "${brew_failed:-}" ] || echo -e "Failed (no bottle?), install prebuilt manually:\n$brew_failed"
