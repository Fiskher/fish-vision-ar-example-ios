# FishVisionAR — iOS Example App

A minimal one-screen iOS app demonstrating the [FishVisionAR SDK](https://github.com/Fiskher/fish-vision-ar-spm): on-device fish species identification and length measurement from a live AR camera feed, plus single-photo length estimation.

The whole integration lives in **one SwiftUI file** — [`ARScannerExampleApp/ContentView.swift`](ARScannerExampleApp/ContentView.swift) — heavily commented so you can copy it into your own app as a starting point. It demonstrates:

- `ARScannerView` + `ARScannerController` — the AR camera view and its imperative handle
- The `onScan` callback delivering species candidates and the measured length
- Both measurement paths, switchable in the UI: the AR pipeline (LiDAR/scene-depth) and `FishSizeEstimator`, the single-photo length regressor
- Opt-in data contribution with a per-scan consent callback and pseudonymised metadata

## Requirements

- Xcode 16+, iOS 17+
- A **physical iPhone or iPad** — ARKit does not run in the Simulator (photo-based length estimation does)
- A **FishVisionAR license key** — contact **ivan@fiskher.no** for an evaluation license

## Run it

1. Open `ARScannerExampleApp.xcodeproj`. Xcode resolves the `FishVisionAR` package automatically from the public manifest repo.
2. In the project settings, set your own **signing team** and a **bundle identifier of your choosing**.
3. In `ContentView.swift`, replace `YOUR_LICENSE_KEY` with the key issued to you. License keys are bound to your app's bundle id — tell us the bundle id you chose in step 2 when requesting the key.
4. Select your device as the run destination, ⌘R, tap **Scan**.

Without a valid license key the app builds and the camera runs, but scans are refused by the runtime license check.

## License

The example-app source in this repository may be freely copied and adapted inside applications that integrate the FishVisionAR SDK. The FishVisionAR SDK itself, including its bundled machine-learning models, is commercial software licensed separately — see the [distribution repository](https://github.com/Fiskher/fish-vision-ar-spm) and contact ivan@fiskher.no for terms.
