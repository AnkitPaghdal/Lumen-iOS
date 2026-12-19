# Lumen for iPhone

A SwiftUI version of Lumen for iPhone and iPad (iOS 16 or later). It supports Xtream Codes, Stalker portals and M3U playlists.

## What's in it
- **Profiles**: add, edit, duplicate (a duplicate gets a fresh Stalker identity) and delete. Passwords are kept in the iOS Keychain. Lumen reconnects to the last profile you used. If you paste an Xtream `get.php` M3U link, Lumen switches it to Xtream mode.
- **Home**: a hero banner, Continue watching, Favourite channels, Newly added, Top rated and New series.
- **Live TV**: category chips, ★ Favourites, search, and long-press or swipe to add a favourite. The player shows the now/next guide.
- **Movies and Series**: browse by category, then a poster grid with search and sort, then the detail page with Resume or Start over. Series have a season picker, a watched mark on each episode, Continue SxEy, and autoplay of the next episode.
- **Global search** across channels, movies and series.
- **Player**:
  - Swipe left or right to seek. Swipe up or down on the left side for brightness and on the right side for volume.
  - Double-tap to skip back or forward.
  - Speed control, fit or fill, rotation lock, a control lock, AirPlay and picture in picture.
  - Live channels have up/down buttons, and movies resume where you left off.
- **Two engines**: Apple's AVPlayer handles HLS and MP4, and VLC (MobileVLCKit) handles MKV, TS, AVI and the rest. If a stream fails, Lumen tries the other engine or format by itself. For Xtream live channels it tries `.m3u8` first, then `.ts`.

## Build the .ipa (no Mac needed)
1. Create a GitHub repository (private is fine) and upload **everything in this folder**, including the hidden `.github` folder.
2. Open the repo's **Actions** tab. The *Build iPhone app (unsigned IPA)* workflow starts by itself on every push. You can also start it with **Run workflow**.
3. The build takes about 10–15 minutes. When it finishes, download the **Lumen-iOS-ipa** artifact and unzip it to get `Lumen.ipa`.
4. If the build fails, download the **build-log** artifact and send it to Claude.

## Install with Sideloadly (Windows)
1. Install iTunes and iCloud **from apple.com**, not the Microsoft Store versions. Then install Sideloadly.
2. Connect your iPhone by cable and tap **Trust** on the phone.
3. Drag `Lumen.ipa` into Sideloadly, enter your Apple ID and press **Start**.
4. On the iPhone, open **Settings → General → VPN & Device Management**, tap your Apple ID and tap **Trust**.
5. On iOS 16 or later, turn on **Settings → Privacy & Security → Developer Mode** and restart the phone when it asks.

With a free Apple ID, the app stops opening after **7 days**. Re-sign it in Sideloadly, or use AltStore, which refreshes it automatically over Wi-Fi.

## Project layout
- `Sources/Core`: models and providers (Xtream, Stalker, M3U), written with Foundation only.
- `Sources/App`: SwiftUI screens, stores and the player (`Player/`).
- `project.yml`: the XcodeGen project definition. `Podfile` adds VLC.
- `.github/workflows/build-ipa.yml`: the cloud build.

Bundle id: `com.lumentv.ios`. If CocoaPods fails, the build still completes, but without the VLC engine (Apple player only). The More tab shows which engine the build includes.
