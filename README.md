# Spot

Spot is an unofficial iPhone and iPad client for Google Find My Device / Find Hub trackers.

> This is a modified version of [leonboe1/Spot](https://github.com/leonboe1/Spot), changed in December 2026 to also show Samsung SmartTags. See [Samsung SmartTags](#samsung-smarttags).

## Screenshots

<p align="center">
  <img src="docs/images/SpotDeviceList.png" alt="Spot device list" width="30%">
  <img src="docs/images/SpotDeviceView.png" alt="Tracker details and location reports" width="30%">
  <img src="docs/images/SpotPrecisionFinding.png" alt="Nearby tracker finding" width="30%">
</p>

## Features

- Sign in with your own Google account and recover the encryption keys for your trackers.
- View existing trackers, manually refresh encrypted location reports, and browse locally stored location history.
- Find nearby trackers over Bluetooth and play their sound.
- Rename trackers, accept sharing invitations, manage sharing and lost mode, or remove an existing device.
- Create an ESP32-based tracker and copy its identifier for the ESP32 firmware.
- Report real sightings of your own nearby trackers, including during background Bluetooth scanning when permission is granted.

Pair commercial trackers using a compatible Android phone. ESP32 tracker creation is available through Add Device → Create Own Device. For the ESP32 firmware and an explanation of how it works, see [GoogleFindMyTools](https://github.com/leonboe1/GoogleFindMyTools).

## Samsung SmartTags

Sign in with a Samsung account, from the tracker list or from Settings, and the SmartTags of that account appear below your Google trackers with their last known location and the last seven days of history. The sign-in happens on Samsung's own page in the system's sign-in browser; the app never sees the password.

What to expect:

- The location is the last one Samsung's network reported. A refresh reads it again; it cannot make the tag report a new one.
- A sound request reaches the tag through a Samsung Galaxy phone or tablet near it. With none around, nothing sounds.
- With end-to-end encryption turned on in SmartThings, the location is encrypted and is not shown.
- Samsung has no public API for this. The app speaks the protocol of Samsung's own apps, which Samsung can change at any time, and is not affiliated with or endorsed by Samsung.

The protocol lives in `Packages/SamsungFind`, with tests that run on a Mac: `swift test --package-path Packages/SamsungFind`.

## Build

You need macOS, Xcode 16.1 or newer, and an iPhone or iPad running iOS/iPadOS 18.1 or newer. A simulator can display the interface; Bluetooth tracker communication requires a physical device.

1. Open `Spot.xcodeproj` in Xcode. Allow Swift Package Manager to resolve the public dependencies.
2. Select your signing team and a bundle identifier in the Spot target's Signing & Capabilities settings.
3. Build and run. Grant the Bluetooth and location permissions you want to use, then sign in with your own account.

The Firebase client configuration required by the service integration is included. Account tokens and tracker keys are acquired at runtime and are not included in the source.

To check an unsigned simulator build:

```sh
xcodebuild -project Spot.xcodeproj -scheme Spot -configuration Release \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/SpotBuild CODE_SIGNING_ALLOWED=NO build
```

## Source layout

- `Spot/`: SwiftUI app, Bluetooth communication, account authentication, encrypted network requests, and local persistence.
- `Packages/SamsungFind/`: Samsung Account sign-in and the SmartThings requests for SmartTags.
- `Licenses/`: notices for third-party code and public package dependencies.

## Data and service limitations

Sign-in happens in an embedded Google web view. Persistent authentication tokens, owner and shared encryption keys, and FCM/GCM credentials are stored locally in Keychain. Ordinary preferences remain in UserDefaults, and location history uses Core Data. Logging out clears authentication and stored Keychain credentials but retains local location history. The Samsung sign-in is also kept in Keychain, and has its own sign-out in Settings.

The Bluetooth discovery flow matches trackers against the signed-in account's device list before reporting. Location collection uses the existing Core Location freshness and accuracy filters. Ordinary sighting uploads follow the `uploadInterval` setting, which defaults to disabled. Automatic unwanted-tracking-mode resets attempt a location upload before sending the Bluetooth command, regardless of whether the upload succeeds. Background updates depend on system scheduling and granted permissions.

This app uses unofficial service protocols. Service changes can break login, push delivery, device management, or location retrieval. This release has no guarantee of service compatibility and is not affiliated with or endorsed by Google or Samsung.

## License and icon

Copyright © 2024–2026 Leon Böttger; SmartTag support added in December 2026 by the maintainers of this fork. The application code is licensed under **GNU GPL version 3 only**, subject to the third-party notices. See [LICENSE](LICENSE) for the full license and [LICENSING.md](LICENSING.md) for scope.

The original Spot icon is excluded from the open-source license, so this fork uses its own.

Third-party code retains its own license.
