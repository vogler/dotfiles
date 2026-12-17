# macOS 26 (Tahoe) Upgrade Checklist

Tracks packages, workarounds, and configs currently blocked or held back on **macOS 15 (Sequoia)** that should be revisited after upgrading to **macOS 26 (Tahoe)**.

Run [../../bin/brew-macos-blocked.ts](../../bin/brew-macos-blocked.ts) anytime to refresh the Homebrew list:

```sh
./bin/brew-macos-blocked.ts --brew-sh omniwm
```

## Workarounds to Replace After Upgrading

- **Quick Look `.mkv` / x265 previews**
  - **On Sequoia:** `QLCodec` (`/Applications/QLCodec.app`) as a Quick Look preview `.appex` workaround (`quicklook-video` 3.x conflicts with it via `QLVideo Formats.appex` while requiring Tahoe for Quick Look/AVFoundation playback).
  - **After Tahoe upgrade:** Remove `/Applications/QLCodec.app` and use `brew install --cask quicklook-video` (v3.x Media Extensions — natively adds `.mkv`/x265 support to Quick Look, Finder thumbnails, QuickTime Player, and Spotlight subtitle/chapter search).

## Homebrew Packages Blocked on Sequoia (macOS >= 26)

- **`omniwm`** — requires macOS >= 26 (`brew install --cask omniwm`)
- **`spotmenu`** — commented out in [brew.sh](brew.sh#L151) ("only works on Tahoe")

## Installed Homebrew Casks Capped at Older Versions on Sequoia

- **`betterdisplay`** — capped at `4.3.7` on Sequoia (latest on Tahoe: `5.4.1+`)
- **`raycast`** — capped at `1.104.39` on Sequoia (latest on Tahoe: `2.18+`)
