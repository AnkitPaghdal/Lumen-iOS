# Onyx TV for iPhone (formerly Lumen)

A SwiftUI IPTV player for iPhone and iPad (iOS 16 or later), branded Onyx TV to match the Android and LG apps. It supports Xtream Codes, Stalker portals and M3U playlists, and is licensed through the Onyx/Lumen licence portal (trial, activation keys, provider codes, provider-assigned logins).

## What's in it
- **Licence**: consent with Privacy Policy and Terms, free trial (length set in the portal), activation key, provider code, customer code, provider-assigned IPTV login.
- **Profiles**: add, edit, duplicate (a duplicate gets a fresh Stalker identity) and delete. Passwords are kept in the iOS Keychain. The app reconnects to the last profile you used. Provider-assigned logins show only "Connected to <name>".
- **Home**: a hero banner, Continue watching, Favourite channels, Newly added, Top rated and New series.
- **Live TV**: categories, favourites, search, preview player, pause and seek within the delay, Xtream catch-up.
- **Movies and Series** (Stalker: one VOD tab): categories, grid or list, detail pages with Resume or Start over, seasons and episodes.
- **Adult lock**: adult categories and titles ask for a PIN (default 7700).
- **Search** across channels, movies and series.
- **Player**: swipe to seek, brightness and volume; double-tap skip; speed; audio and subtitle tracks; AirPlay and picture in picture; "Ends at" time.
- **Two engines**: Apple's AVPlayer (HLS, MP4) and VLC (MKV, TS, AVI and the rest), with automatic fallback.

## Build the .ipa (no Mac needed)
Every push to `main` runs *Build iPhone app (unsigned IPA)* in the Actions tab and publishes `Lumen.ipa` as a GitHub Release (`build-N`). If the build fails, an issue "Build #N failed" is opened with the errors.

## Install with Sideloadly (Windows)
1. Install iTunes and iCloud **from apple.com**, not the Microsoft Store versions. Then install Sideloadly.
2. Connect your iPhone by cable and tap **Trust** on the phone.
3. Drag the .ipa into Sideloadly, enter your Apple ID and press **Start**.
4. On the iPhone, open **Settings → General → VPN & Device Management**, tap your Apple ID and tap **Trust**.
5. On iOS 16 or later, turn on **Settings → Privacy & Security → Developer Mode** and restart the phone when it asks.

With a free Apple ID, the app stops opening after **7 days**. Re-sign it in Sideloadly, or use AltStore, which refreshes it automatically over Wi-Fi.

## Project layout
- `Sources/Core`: models and providers (Xtream, Stalker, M3U), written with Foundation only.
- `Sources/App`: SwiftUI screens, licence, stores and the player (`Player/`).
- `project.yml`: the XcodeGen project definition. `Podfile` adds VLC.
- `.github/workflows/build-ipa.yml`: the cloud build.

Bundle id: `com.lumentv.ios` (unchanged so updates install over older builds).
