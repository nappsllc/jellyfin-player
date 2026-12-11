<p align="center">
  <img src="docs/icon.png" width="160" height="160" alt="JellyPlayer icon">
</p>

<h1 align="center">JellyPlayer</h1>

<p align="center">
  A small native iOS audio player for Jellyfin. Pick a folder, press play.
</p>

<p align="center">
  <a href="https://github.com/nappsllc/jellyfin-player/releases/latest"><img src="https://img.shields.io/github/v/release/nappsllc/jellyfin-player?label=release&color=7b3fe4" alt="Latest release"></a>
  <a href="https://github.com/nappsllc/jellyfin-player/actions/workflows/build-ipa.yml"><img src="https://img.shields.io/github/actions/workflow/status/nappsllc/jellyfin-player/build-ipa.yml?branch=main&label=build" alt="Build status"></a>
  <img src="https://img.shields.io/badge/iOS-17%2B-000000?logo=apple&logoColor=white" alt="iOS 17+">
  <img src="https://img.shields.io/badge/Swift-5-F05138?logo=swift&logoColor=white" alt="Swift 5">
  <img src="https://img.shields.io/badge/SwiftUI-blue?logo=swift&logoColor=white" alt="SwiftUI">
  <img src="https://img.shields.io/badge/Jellyfin-server-00A4DC?logo=jellyfin&logoColor=white" alt="Jellyfin">
  <a href="https://github.com/nappsllc/jellyfin-player/releases"><img src="https://img.shields.io/github/downloads/nappsllc/jellyfin-player/total?color=success" alt="Downloads"></a>
</p>

<p align="center">
  <img src="docs/screenshots/player-light.png" width="250" alt="Song list and player">
  &nbsp;
  <img src="docs/screenshots/player-dark.png" width="250" alt="Song list and player in dark mode">
  &nbsp;
  <img src="docs/screenshots/settings.png" width="250" alt="Settings">
</p>

<p align="center">
  <img src="docs/screenshots/landscape.png" width="780" alt="Landscape: player on the left, songs on the right">
</p>

A small native iOS (SwiftUI) audio player for Jellyfin. Pick one folder on your server, and the app shows every song in it (title, artist, album, cover art) and plays it. It can start playing automatically when it opens, and can shuffle.

Screenshots are taken in the iOS Simulator against the bundled [demo server](demo-server/) by the **Screenshots** workflow (Actions → Screenshots → Run workflow refreshes them).

## Features

**Playing**
- Big cover with play/pause, previous and next right on it, a scrubber, and the song list underneath. Tap any song to play from there.
- Hold previous or next to rewind or fast-forward.
- Long titles and artists slide so you can read them in full.
- Search the folder by title, artist or album.
- Shuffle, and the folder plays on a loop.
- Keeps playing in the background, with lock screen, Control Center, headphone, Bluetooth and car controls, covers included.
- Picks up again after a phone call, alarm or Siri, and pauses when headphones are unplugged.
- Formats iOS can't decode are transcoded to AAC by the server automatically.

**Library**
- Sign in to any Jellyfin server (local `http://` or remote `https://`). The token is kept in the Keychain.
- Browse libraries and folders with their covers and pick the one to play from. Songs in subfolders are included.
- Optional Cloudflare Access service token, to reach a server behind a Cloudflare Tunnel without a VPN ([how](#reach-your-server-from-anywhere-with-cloudflare-no-vpn)).

**Layout**
- Portrait: player above the list. Landscape: player on the left, songs on the right.
- iPhone Duo: uses the whole inner screen when unfolded ([see below](#iphone-duo)).
- Light and dark mode. Rotating, folding and unfolding keep playback going.

<p align="center">
  <img src="docs/screenshots/landscape-dark.png" width="780" alt="Landscape in dark mode">
</p>

## Settings

| Setting | Default | What it does |
| --- | --- | --- |
| **Auto-play on launch** | On | Music starts as soon as the app opens, from the saved song list, before the server even answers. |
| **Shuffle** | Off | Plays the folder in random order. |
| **Play saved songs only** | Off | Offline mode for trips with no network: the list shows only songs saved on the iPhone, and the server isn't contacted at all. |
| **Download ahead** | 1 minute | How much of the playing song is fetched past the current spot: 30 seconds, 1, 2 or 5 minutes, or the whole song. The rest comes in as it plays, so skipping through songs doesn't waste data. Jumping ahead fetches from the new spot first, then fills in the gap. |
| **Download next song** | Off | Saves the following song in advance so it starts instantly. Off means only the next cover is loaded early (for the car display). |
| **Save played songs on device** | On | Songs played to the end, and covers, are kept on the iPhone so they load instantly and play offline. |
| **Keep up to** | 1 GB | Storage limit for saved songs, 0 to 100 GB. When it's full, the songs played longest ago are removed first. |
| **Download all** | Off | Saves every song in the folder, one by one, ignoring the limit, with progress ("8 of 67 · 12% · 312 MB"). Checks the server for new songs every few minutes. Runs while the app is open or playing. Pairs with *Play saved songs only*. |
| **Used / Clear cache** | | Shows how much space saved songs take, and deletes them. |
| **Cloudflare Access** | Empty | Service token Client ID and Secret for a server behind Cloudflare Access. |
| **Cover log** | | A log of how each cover was loaded and sent to the lock screen and car, to copy when reporting a problem. |

## iPhone Duo

JellyPlayer is built with the iOS 27.1+ SDK, so on the foldable iPhone Duo it fills the whole inner screen instead of running in a small letterboxed window. Unfolded, it switches to the side-by-side layout: player on the left, songs on the right. Folded, the cover screen gets the regular phone layout. Folding and unfolding keep the music playing.

<p align="center">
  <img src="docs/screenshots/duo-folded.png" width="300" alt="JellyPlayer on the iPhone Duo cover screen">
</p>

## Reach your server from anywhere with Cloudflare (no VPN)

Instead of a VPN, you can publish Jellyfin through a free **Cloudflare Tunnel** and lock it with **Cloudflare Access**. The app sends a service token with every request (songs list, audio stream, downloads, covers), so it connects directly at full speed, with nothing else to install on the phone. Anyone without the token gets nothing.

You need a domain on Cloudflare (free plan is fine).

1. **Tunnel.** In the [Cloudflare dashboard](https://one.dash.cloudflare.com) → Zero Trust → Networks → Tunnels → *Create a tunnel* (Cloudflared). Install the connector on the machine that runs Jellyfin with the command it shows. Add a *Public hostname*, e.g. `music.example.com`, with service `http://localhost:8096` (use your server's port, e.g. `3000`).
2. **Service token.** Zero Trust → Access → Service credentials → Service Tokens → *Create Service Token*. Name it `JellyPlayer`, pick a long duration (or Non-expiring), and copy the **Client ID** and **Client Secret** right away. The secret is shown only once.
3. **Access application.** Zero Trust → Access → Applications → *Add an application* → Self-hosted. Domain: `music.example.com`. Add a policy with action **Service Auth** and include *Service Token* → `JellyPlayer`. (With the usual *Allow* action, Cloudflare shows a login page that the app can't get past.)
4. **In the app.** Settings → *Cloudflare Access* → paste the Client ID and Client Secret → *Save token*. Then sign in with server URL `https://music.example.com` (no port).

The ID and secret are stored in the iPhone's Keychain. To stop using it, tap *Remove token*. If the app reports HTTP 403, the token is wrong or not in the policy; if it says Cloudflare asked for a login, the policy action isn't Service Auth.

Already signed in with your LAN address? Sign out, sign in again with the Cloudflare address, and pick your folder again. Saved songs stay on the phone.

## Run it

Needs a Mac with Xcode 16 or newer and iOS 17+ on the device.

1. Open `JellyPlayer.xcodeproj`.
2. Select the **JellyPlayer** target → *Signing & Capabilities* → choose your Team (a free Apple ID works for your own phone).
3. Pick your iPhone or a simulator and press Run.
4. On first launch Settings opens: enter the server URL (e.g. `http://192.168.1.10:8096`), username and password, then choose a folder.

## Install and auto-update with SideStore (recommended)

Every push to `main` publishes a GitHub release with `JellyPlayer-v1.0.N.ipa` (version in the name) and a SideStore/AltStore source feed.

1. Install SideStore on the iPhone, e.g. with [iloader](https://github.com/nab138/iloader) ("SideStore (Stable)"), and install LocalDevVPN from the App Store.
2. In SideStore → **Sources** → **+**, add:
   `https://github.com/nappsllc/jellyfin-player/releases/latest/download/apps.json`
3. Install JellyPlayer from that source. SideStore refreshes it every 7 days on the phone and offers new versions as updates.

## Install from Windows (no Mac, no paid account)

Every push to `main` builds an unsigned `JellyPlayer-v1.0.N.ipa` on GitHub's Mac runners.

1. Open the repo's **Actions** tab → latest **Build IPA** run → download the **JellyPlayer-v1.0.N-ipa** artifact and unzip it.
2. Install it with [Sideloadly](https://sideloadly.io) or [AltStore](https://altstore.io), signing in with your free Apple ID. AltStore can refresh it automatically.
3. On the iPhone: turn on **Developer Mode** (Settings → Privacy & Security), and trust your Apple ID under Settings → General → VPN & Device Management.

With a free Apple ID the app expires after 7 days and has to be re-signed (AltStore does this for you while your PC is reachable).

If the project ever gets out of shape, `brew install xcodegen && xcodegen` regenerates it from `project.yml`.

## App Store / TestFlight

Run **Actions → Upload to TestFlight** by hand. It archives, signs with Xcode cloud signing, and uploads to App Store Connect. It needs the secrets listed at the top of `.github/workflows/testflight.yml`. The listing text is in `AppStore/listing.md` and the privacy policy is in `PRIVACY.md`.

## Code map

| File | What it does |
| --- | --- |
| `JellyfinClient.swift` | Jellyfin REST calls: sign in, list libraries/folders/songs, stream and cover URLs |
| `AudioPlayer.swift` | AVPlayer queue, shuffle, background audio, lock screen controls |
| `AppModel.swift` | Settings, selected folder, auto-play on launch |
| `SessionStore.swift` | Keychain storage for the login |
| `CloudflareAccess.swift` | Optional Cloudflare Access service token (Keychain) and its request headers |
| `Views/` | Song list, mini player, settings, folder picker |
