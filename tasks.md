# Tasks

## Rex

- [ ] **Inline gray CWD alongside custom OSC 2 tab titles**: Rex currently renders the grayed-out working directory only for generated titles (`<Program> <path>`), and moves the path to the hover popover once a program sets an OSC 2 title (e.g. via [.gemini/antigravity-cli/title.sh](.gemini/antigravity-cli/title.sh)). Check future Rex releases or request in the Rex Discord.
- [ ] **Native `agy` support in `rex skill setup`**: Replace the custom [.config/rex/agy-session-start.sh](.config/rex/agy-session-start.sh) + [.gemini/config/hooks.json](.gemini/config/hooks.json) wrapper once Rex adds `--agent agy`.

## Antigravity CLI (`agy`)

- [ ] **Portable base `settings.json` in dotfiles**: Track non-sensitive defaults (e.g. `showTips`, `showFeedbackSurvey`, `title`, base `permissions.allow`, excluding `trustedWorkspaces`) in `dotfiles` and merge into `~/.gemini/antigravity-cli/settings.json` from [setup.sh](setup.sh) using array union (`unique`) for `permissions.{allow,deny,ask}`. Also add a quick way to diff local settings against documented defaults.
- [ ] **Upstream Rex integration issues**: Track [OSC 7577 Program Resume Protocol (#1939)](https://github.com/google-antigravity/antigravity-cli/issues/1939) and OSC 7501 status fixes ([#1915](https://github.com/google-antigravity/antigravity-cli/issues/1915), [#1765](https://github.com/google-antigravity/antigravity-cli/issues/1765)).

## macOS

- [ ] **macOS 26 (Tahoe) upgrade**: Follow [install/macos/macos-26-upgrade.md](install/macos/macos-26-upgrade.md) after upgrading from Sequoia (`QLCodec` → `quicklook-video`, `omniwm`, `spotmenu`, `betterdisplay`, `raycast`).
