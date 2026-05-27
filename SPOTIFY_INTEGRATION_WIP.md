# Spotify integration — WORK IN PROGRESS

Branch: `spotify-integration`. This is an in-progress feature; not all stages are
testable yet (see Blocker).

## Why librespot (not the Web Playback SDK)

Spotify audio is Widevine-DRM. The Web Playback SDK only decrypts through a
Widevine CDM, which exists in Chrome/Safari.app but **not in `WKWebView`** — so
in-WebView Spotify playback is impossible. Instead we embed **librespot** (the
open-source Spotify Connect engine): it logs in with our OAuth token and plays
audio natively. librespot accepts our PKCE Web-API access token directly via
`--access-token` (one OAuth covers both playback and control).

## Architecture (three planes)

```
AUDIO    librespot child process  → real Spotify Connect device, native decode/play
CONTROL  transport keys → Spotify Connect Web API → drive the librespot device
                          now-playing ← currently-playing endpoint
VIS/EQ   librespot --backend pipe → S16LE PCM (44.1kHz stereo) → Swift → winamp://
         stream → WebView AudioWorklet (EQ biquads + analyser → speakers)   [TODO]
```

## Files

- `Sources/Spotify.swift` — OAuth Authorization Code + PKCE (no client secret),
  loopback-redirect interception, token persist/refresh.
- `Sources/Librespot.swift` — librespot process manager (resolve bundled→PATH,
  spawn with token/cache/bitrate, rodio backend now; `pcmMode`/`onPCM` ready for
  the pipe route).
- `Sources/main.swift` — Spotify menu, token bridge, librespot lifecycle.
- `Resources/web/spotify.js` — control plane (device discovery + transport +
  now-playing via Web API).
- `Resources/web/index.html` — routes transport keys to Spotify when connected.
- `build.sh` — bundles + signs librespot into `Contents/MacOS/`.

## Stage status

- [x] OAuth PKCE + token refresh
- [~] **Stage A** native playback via librespot — code complete, blocked on testing
- [ ] **Stage B** pipe PCM into the WebView (AudioWorklet playback)
- [ ] **Stage C** 10-band EQ (biquads mirroring Webamp sliders + preamp)
- [ ] **Stage D** visualizer fed from the analyser
- [ ] **Stage E** in-app search/browse window → play on the engine

## BLOCKER (Spotify-side, not a code bug)

Right after upgrading to Premium, the Web API returns 403 *"Active premium
subscription required for the owner of the app. When the subscription status
changes, it can take a few hours before requests are allowed again."* This is
Premium-propagation lag; all playback/search calls 403 until it clears. librespot
also needs Premium to play.

Re-test (200 = unblocked; 401 = reconnect in-app to refresh the token):

```sh
TOKEN=$(python3 -c "import json,os;print(json.load(open(os.path.expanduser('~/Library/Application Support/Winamp/spotify.json')))['accessToken'])")
curl -sS -o /dev/null -w "%{http_code}\n" -H "Authorization: Bearer $TOKEN" https://api.spotify.com/v1/me/player/devices
```

## Setup (for testing once Premium propagates)

1. `brew install librespot`
2. Spotify Developer app with redirect URI **exactly** `http://127.0.0.1:8888/callback`.
3. `./build.sh && open Winamp.app`
4. Spotify menu → Set Client ID… → paste your app's Client ID.
5. Spotify menu → Connect to Spotify… → authorize.

## Notes / TODO

- Bundled librespot is arm64-only (brew bottle); app binary is universal. Needs a
  universal librespot for Intel.
- Client ID is read from `SPOTIFY_CLIENT_ID` env or the in-app prompt; tokens live
  in `~/Library/Application Support/Winamp/spotify.json` (outside the repo).
