<p align="center">
  <img src="assets/icon.png" width="120" alt="Sleeve icon">
</p>
<h1 align="center">Sleeve</h1>
<p align="center">Your Mac wallpaper, always the album you're playing.</p>

<p align="center">
  <img src="assets/before-after.jpg" width="100%" alt="Album cover becomes your wallpaper">
</p>

Sleeve is a tiny macOS menu bar app that watches Apple Music and sets your desktop
wallpaper to the cover of the current album — composited the way the Music app does
it: the sharp square cover floating over a color-matched, blurred background.

## Features

- **High-res artwork** — pulls the cover up to 3000×3000 from the iTunes API, checking
  that the album and artist match what you're playing, and uses the artwork embedded in
  Music when there's no match (local files, offline, albums missing from the store).
- **Instant and idle** — reacts to Music's own play/pause/track notifications instead of
  polling, and only redraws when the album changes, not on every song.
- **Artwork cache** — the last 40 covers stay on disk, so replaying an album needs no
  download.
- **Background styles** — Blur, Frosted Glass, Bokeh, Zoom, Crystal, Mosaic.
- **Texture overlays** (combine with any style) — Grain, Noise, Pixelate.
- **Cover size** and **effect amount** controls.
- Keeps the last cover up when music is paused.
- **Launch at Login** toggle.
- Everything is GPU Core Image; settings apply live within a couple of seconds.
- Native, ~200 KB, no dependencies, no telemetry. The only network call is the public
  iTunes artwork lookup.

## Install

### Build from source (recommended)

No Gatekeeper warnings — a locally built app isn't quarantined.

```sh
# one-time, if you don't have the compiler:
xcode-select --install

git clone https://github.com/jnptzl/sleeve.git
cd sleeve
./build.sh
open "/Applications/Sleeve.app"
```

### Prebuilt download

Grab `Sleeve.app.zip` from the [latest release](../../releases/latest). It's an
unsigned build (no paid Apple Developer account), so macOS quarantines it — clear the
flag once:

```sh
# after unzipping and moving Sleeve.app to /Applications:
xattr -dr com.apple.quarantine "/Applications/Sleeve.app"
open "/Applications/Sleeve.app"
```

On first launch, approve the one-time prompt to **control Music** — that's how Sleeve
reads the current track and its embedded artwork. It changes nothing in Music; it only
reads what's playing. (Since 1.1 it no longer asks to control System Events.)

## Usage

Click the menu bar icon (a record on a sleeve):

- **Album Art Wallpaper** — on/off (off restores your previous wallpaper)
- **Cover Size** · **Background Style** · **Texture** · **Effect Amount**
- **Launch at Login**

## How it works

```
Apple Music (playerInfo notification)  →  album
            + one AppleScript read per new track  →  album artist
        │
        ▼
artwork cache  →  or iTunes Search API, best match  →  3000×3000 cover
                    (fallback: artwork embedded in Music, via AppleScript)
        │
        ▼
Core Image  →  aspect-fill + blur/style + texture + sharp centered cover + shadow
        │
        ▼
NSWorkspace.setDesktopImageURL  →  every display
```

It's a single Swift file (`app.swift`): Music reading, fetch, compositor, menu, and the
watch loop. `icon.swift` generates the app icon; `build.sh` compiles, ad-hoc signs, and
installs to `/Applications`.

## Requirements

macOS 13+, the Apple Music app, and Xcode Command Line Tools to build.

## Contributing

PRs welcome. To change the app's identity for your own fork, edit `NAME` / `BUNDLE_ID`
at the top of `build.sh`.

## License

[GPL-3.0-or-later](LICENSE) © 0xjean
