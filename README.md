# macOS Native Winamp (with skins)

A native macOS app that brings the classic **Winamp 2** experience to your Mac —
pixel-perfect skins, the spectrum visualizer, the equalizer, the playlist editor,
and `.wsz` skin support — wrapped in a real, lightweight native shell.

> **Credit where it's due:** the entire Winamp UI and audio engine is
> [**Webamp**](https://github.com/captbaritone/webamp) by Jordan Eldredge
> (`captbaritone`) and contributors — an MIT-licensed reimplementation of Winamp 2.9
> in the browser. This project is **only the native macOS wrapper** around it.
> Huge thanks to the Webamp project; without it this wouldn't exist.

This is an **unofficial, non-commercial hobby project**. It is not affiliated with
Nullsoft or Winamp. "Winamp" and the Winamp logo are trademarks of their respective
owners.

---

## What it actually is

Webamp is a web app. This project hosts it inside a native `WKWebView` and adds the
things a web page can't do on its own, so it feels like a real Mac app:

- A **borderless, transparent, full-screen canvas** so the three Winamp windows
  float on your desktop and can be dragged independently (the native shell toggles
  click-through so clicks land on the windows and pass through everywhere else).
- **Local file playback** — macOS file pickers, "Open With" / default-player support,
  drag-free file loading (audio is read natively and handed to Webamp as blobs,
  because `WKWebView`'s media element can't load a custom URL scheme directly).
- **Native menus**, **keyboard shortcuts**, **session persistence**, **Double Size
  mode**, a **dynamic Skins menu** that scans a user folder, and a **universal,
  code-signed** build.

## Features

- Classic Winamp 2 main / equalizer / playlist windows (rendered by Webamp)
- Real spectrum **visualizer** and functional **10-band EQ + preamp**
- Plays **MP3, M4A/AAC, WAV, AIFF, FLAC, OGG** (anything WebKit decodes)
- **Default-player / Open With** support for audio files and `.m3u`/`.pls` playlists
- **Playlist** add (files + folders), and native **Open / Save Playlist** (real `.m3u`)
- **Skins**: bundled classic skin + a dynamic menu of any `.wsz` you add
- **Double Size** mode (`⌘D`)
- **Session persistence** — playlist, last track + position, EQ, volume/balance, and
  Double-Size are restored on relaunch
- **Spotify integration** — connect a Spotify Premium account (OAuth/PKCE) and drive
  playback with the classic Winamp transport keys (see below)
- **Universal binary** (Apple Silicon + Intel), ad-hoc signed

## Requirements

- macOS 12+
- Xcode Command Line Tools (`xcode-select --install`) — provides `swiftc`

## Build & run

```bash
git clone https://github.com/etedgy/macos-native-winamp-with-skins.git
cd macos-native-winamp-with-skins
./build.sh          # compiles a universal, signed Winamp.app
open Winamp.app
```

`build.sh` compiles the Swift sources, generates the app icon, bundles the web
assets + the classic base skin, writes `Info.plist`, and ad-hoc code-signs the app.

## Getting more skins

Only the classic base skin is included (community skins are third-party artwork and
aren't redistributed here). Two ways to add skins:

```bash
# Download the most-popular community skins from the Internet Archive
python3 scripts/fetch_skins.py 200      # grabs ~200 into Resources/skins/
./build.sh                              # rebuild to bundle them
```

or, at runtime, drop any `.wsz` into **Skins → Open Skins Folder**
(`~/Library/Application Support/Winamp/Skins/`) — they appear in the Skins menu on
next launch. **Load Skin… (⌘K)** loads a one-off `.wsz`.

## Spotify integration

Connect a Spotify account and the Winamp transport keys (`Space`, `Z X C V B`,
arrows) drive Spotify instead of local playback. Now-playing shows in the
**Spotify** menu.

One-time setup (you bring your own Spotify app — no keys are bundled):

1. Create an app at the [Spotify Developer Dashboard](https://developer.spotify.com/dashboard).
2. Add this **Redirect URI** to it exactly: `http://127.0.0.1:8888/callback`
3. Copy the app's **Client ID** and give it to Winamp, either:
   - **Spotify → Set Client ID…**, or
   - launch with `SPOTIFY_CLIENT_ID=<id> open Winamp.app`
4. **Spotify → Connect to Spotify…** — a login window appears; authorize once.
   Tokens are stored in `~/Library/Application Support/Winamp/spotify.json` and
   refreshed automatically. **Spotify → Disconnect** clears them.

Auth uses the Authorization Code + PKCE flow, so there is **no client secret** to
store.

**Where the audio plays.** Spotify audio is DRM-protected (Widevine), and
`WKWebView` on macOS has no Widevine, so the in-app Web Playback SDK device
usually can't render audio. When that happens Winamp degrades gracefully: it
controls whatever Spotify device is already active (your phone, the desktop app,
another browser) over the Connect API. Transport, seek, volume and now-playing all
work; only the speaker that actually plays differs. **Spotify Premium is required**
either way.

## Keyboard shortcuts

| Key | Action |
|-----|--------|
| `Space` | Play / pause |
| `←` / `→` | Seek 5s (hold `Shift` for 10s) |
| `↑` / `↓` | Volume |
| `Z` `X` `C` `V` `B` | Prev / Play / Pause / Stop / Next |
| `⌘O` | Open songs |
| `⌘L` / `⌘S` | Open / Save playlist |
| `⌘D` | Double Size |
| `⌘K` | Load skin (.wsz) |

## How it works

```
┌─────────────────────────── Winamp.app (native Swift) ──────────────────────────┐
│  AppDelegate / CanvasWindow      borderless, transparent, full-screen NSWindow   │
│  click-through poll              toggles ignoresMouseEvents over Webamp windows  │
│  WKURLSchemeHandler  winamp://   serves bundled web assets, skins, local audio   │
│  application(open:)              default-player / Open With → plays the file      │
│  session state                   ~/Library/Application Support/Winamp/state.json  │
│                                                                                   │
│   ┌──────────────────────── WKWebView (Webamp) ───────────────────────────┐      │
│   │  index.html boots Webamp; native ⇄ JS hooks for tracks, skins, EQ, …   │      │
│   └────────────────────────────────────────────────────────────────────────┘      │
└───────────────────────────────────────────────────────────────────────────────┘
```

Audio note: `WKWebView`'s `HTMLMediaElement` can't load a custom URL scheme, so the
native side serves files over `winamp://`, JS `fetch()`es them to a `blob:` URL, and
hands that to Webamp (which plays it and feeds the visualizer/EQ).

## Known limitations

- **Not notarized.** Since it isn't signed with an Apple Developer ID, other Macs will
  block it on first open. Remove the quarantine flag to run it:
  `xattr -dr com.apple.quarantine /Applications/Winamp.app` (or right-click → Open →
  System Settings → Privacy & Security → Open Anyway).
- **WMA** files won't play (WebKit has no WMA codec), even though they can be opened.
- **Seamless skin switching** isn't possible: Webamp's in-place `setSkinFromUrl` crashes
  the WKWebView renderer, so switching recreates the instance (a brief rebuild).
- **Very large playlists** load every track into memory as a blob; a few hundred tracks
  is fine, thousands of large files will be memory-heavy.
- The icon is an original spectrum-analyzer mark; the official Winamp logo is a
  trademark and isn't included.

## Credits

- **[Webamp](https://github.com/captbaritone/webamp)** — Jordan Eldredge & contributors (MIT) — the engine doing all the real work.
- Classic **base-2.91** skin — the original Winamp 2 skin, shipped with Webamp.
- **[Internet Archive – winampskins](https://archive.org/details/winampskins)** — source of community skins (via `scripts/fetch_skins.py`).

## License

[MIT](LICENSE) for the native wrapper code in this repository. Webamp and the skins
retain their own licenses/ownership (see `LICENSE` for details).
