//
//  ContentView.swift
//  ARScannerExampleApp
//
//  A minimum-viable FishVisionAR integration in a single file. External
//  developers can use this as a starting point — copy it into your own
//  iOS app, swap in your license key, adjust the visual styling to fit
//  your brand, and you have a working scanner.
//
//  Four SDK touch-points are demonstrated:
//
//    1. `ARScannerController` — the imperative handle. Owned by the
//       host view as `@StateObject`. Drives capture and publishes
//       `isReady` / `isScanning` so the UI can reflect the AR session
//       state.
//    2. `ARScannerView` — the SwiftUI view that hosts the AR camera
//       feed and runs the on-device ML pipeline.
//    3. `onScan` — async callback fired on the MainActor for every
//       successful scan, delivering an `ARScanOutcome` (top species,
//       ranked alternatives, length in metres, captured image).
//    4. `estimateLengthCentimeters(from:)` — the headless length
//       regressor. Needs no AR session, no LiDAR and no segmentation,
//       so it also works on library photos and in the Simulator.
//
//  The "AR" switch in the header picks which of the two measurement
//  paths supplies the length, mirroring the switch in the Fishbuddy app:
//
//    on  — the AR pipeline measures the fish (segmentation + scene
//          depth). `ARScanOutcome.measurementMeters` carries the result.
//    off — the AR measurement is skipped entirely (faster capture, no
//          measurement dots) and `FishSizeEstimator` predicts the length
//          from the captured photo instead.
//
//  Layout matters for the AR measurement: give `ARScannerView` a 3:4 frame
//  rather than the full screen (see `body`).
//

import CryptoKit
import SwiftUI
import UIKit
import FishVisionAR

struct ContentView: View {

    // MARK: - SDK state

    /// The scanner controller. Own one as `@StateObject` in the view
    /// that hosts `ARScannerView`. It's a `@MainActor ObservableObject`
    /// so you can react to its published `isReady` / `isScanning`
    /// properties from SwiftUI directly.
    @StateObject private var scanner = ARScannerController(license: Self.license)

    /// Paste the license key issued with your license activation
    /// (ivan@fiskher.no). Keys are bound to your app's bundle id on
    /// the backend, so also set your own bundle identifier + signing
    /// team in the project settings. In production, load the key from
    /// a secure source (Keychain, encrypted remote config,
    /// environment-injected via xcconfig) rather than hard-coding it.
    ///
    /// Used twice: by the scanner view's configuration, and by the
    /// controller itself, because `estimateLengthCentimeters(from:)` is
    /// licensed too and can run before the scanner view is mounted.
    private static let license = ARScannerLicense(key: "YOUR_LICENSE_KEY")

    /// The most recent scan outcome, held in state so the UI can render
    /// it. In a real app you'd typically persist these or feed them
    /// into a domain model.
    @State private var latestOutcome: ARScanOutcome?

    /// Length predicted by `FishSizeEstimator` for the latest capture,
    /// in centimetres. Only populated when the AR switch is off.
    @State private var estimatedLengthCM: Double?

    /// True while `estimateLengthCentimeters(from:)` is in flight, so the
    /// UI can show progress instead of an empty length.
    @State private var isEstimatingLength = false

    /// Which measurement path supplies the length. Persisted so the demo
    /// reopens in the mode you last used. Defaults to the AR pipeline —
    /// Fishbuddy ships the opposite default, since the photo estimate
    /// works on every device and on library photos too.
    @AppStorage("usesARForScanLength") private var usesAR = true

    /// Whether scans are contributed back to FishVisionAR for model
    /// improvement. Off by default — mirrors the SDK's own default. The
    /// value is read per scan through the consent callback (see
    /// `scannerConfiguration`), so flipping it takes effect on the very
    /// next scan without recreating the scanner.
    @AppStorage("contributesScanData") private var contributesScanData = false

    /// The length is predicted from the photo whenever AR measuring is off.
    private var usesSizeEstimator: Bool { !usesAR }

    // MARK: - View body

    var body: some View {
        VStack(spacing: 0) {
            header

            // The AR view owns the ARKit session, the Core ML pipeline, and
            // the on-device measurement geometry. Keep it at 3:4 rather than
            // full screen: the measurement runs on a snapshot of this view,
            // which the segmentation model squeezes into a 448×448 square.
            // A full-screen portrait view (≈ 0.46 wide-to-tall) is distorted
            // about 2.2× by that and measures fish several centimetres short;
            // 3:4 (as in the Fishbuddy app) distorts it only 1.33×.
            GeometryReader { geometry in
                let feed = Self.feedSize(fitting: geometry.size)
                ARScannerView(
                    controller: scanner,
                    configuration: scannerConfiguration,
                    onScan: handleScan
                )
                .frame(width: feed.width, height: feed.height)
                .clipped()
                .overlay(alignment: .bottom) {
                    resultOverlay
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }

            scanButton
                .padding(.vertical, 24)
        }
        .background(Color.black.ignoresSafeArea())
        .task(id: usesSizeEstimator) {
            // Load the regressor as soon as it becomes the selected mode —
            // on appearance or when the switch is flipped — so its one-time
            // Core ML compile finishes well before the scan button is
            // tapped. Warming it at tap time (which we also do, as a
            // backstop) puts that cost on the critical path and makes the
            // length arrive noticeably late on older devices.
            guard usesSizeEstimator else { return }
            // Let the AR session finish starting up first; the compile is
            // heavy and would otherwise compete with it for the CPU.
            try? await Task.sleep(for: .milliseconds(300))
            preloadSizeEstimator()
        }
    }

    // MARK: - Layout

    /// Width-to-height ratio of the camera area (portrait 3:4).
    static let feedAspectRatio: CGFloat = 3.0 / 4.0

    /// The largest 3:4 area that fits in the space between the header and
    /// the scan button.
    static func feedSize(fitting size: CGSize) -> CGSize {
        let height = min(size.height, size.width / feedAspectRatio)
        return CGSize(width: height * feedAspectRatio, height: height)
    }

    // MARK: - Configuration

    /// Everything the SDK needs to operate. The defaults cover the
    /// common case; tweak any field to taste.
    private var scannerConfiguration: ARScannerConfiguration {
        var config = ARScannerConfiguration(license: Self.license)
        // With the size estimator the length comes from the photo, not
        // from a plane-anchored AR measurement, so there is nothing to
        // coach the user towards — hide ARKit's coaching overlay
        // (non-LiDAR devices only).
        config.showsCoachingOverlay = !usesSizeEstimator
        // Skip the AR measurement itself too: we'd only discard its
        // length, and dropping the segmentation frames makes the capture
        // return much sooner (it also means no measurement dots are
        // drawn on the fish).
        //
        // The SDK applies both of these fields live, so flipping the
        // switch takes effect without recreating the scanner.
        config.performsARMeasurement = !usesSizeEstimator
        // Points sampled along the fish's centreline (the SDK default is 5).
        // The nose and tail are extrapolated one step beyond the outermost
        // points, so more points follow a curved body more closely. 7 is
        // what the Fishbuddy app uses.
        config.measurementNodeCount = 7
        // Opt-in data contribution. `dataContribution` itself is read once
        // at session start, so we always pass `.enabled` and let the
        // *consent callback* — checked on every scan — read the toggle's
        // current value. Returning `false` means that scan uploads nothing,
        // which is exactly the SDK's `.disabled` behaviour. This is the
        // recommended pattern for apps with a user-facing consent setting.
        config.dataContribution = .enabled(
            consent: {
                // In your app: return the user's documented consent under
                // your privacy policy. Here: the header toggle.
                UserDefaults.standard.bool(forKey: "contributesScanData")
            },
            metadata: {
                // Everything here is optional and supplied by *you* — the
                // SDK never collects any of it on its own.
                ARScanMetadata(
                    hashedUserId: Self.demoHashedUserId,
                    custom: ["source": "ARScannerExampleApp"]
                )
            }
        )
        // Examples of other optional customisation:
        //   config.scoreThreshold = 0.5
        //   config.enabledGestures = .all
        return config
    }

    /// Pseudonymous per-install user id: SHA-256 of a random UUID minted
    /// once and persisted. Demonstrates the expected shape of
    /// `hashedUserId` — never send a raw account id or email.
    private static let demoHashedUserId: String = {
        let key = "contributionUserId"
        let raw: String
        if let existing = UserDefaults.standard.string(forKey: key) {
            raw = existing
        } else {
            raw = UUID().uuidString
            UserDefaults.standard.set(raw, forKey: key)
        }
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }()

    // MARK: - Overlays

    private var header: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "viewfinder.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.tint)
                Text("FishVisionAR Example")
                    .font(.headline)
                    .foregroundStyle(.white)
                Spacer()
                Image(systemName: scanner.isReady ? "checkmark.circle.fill" : "ellipsis.circle")
                    .font(.subheadline)
                    .foregroundStyle(scanner.isReady ? .green : .white.opacity(0.5))
                    .help(scanner.isReady ? "AR session ready" : "AR session warming up")
            }
            measurementModeRow
            contributionRow
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial, in: Rectangle())
    }

    /// Opt-in switch for contributing scans back to FishVisionAR. The
    /// consent callback in `scannerConfiguration` reads this value on
    /// every scan, so it takes effect immediately.
    private var contributionRow: some View {
        HStack(spacing: 12) {
            Toggle("Contribute", isOn: $contributesScanData)
                .fixedSize()
                .foregroundStyle(.white)
            Text(contributesScanData
                 ? "Scans are uploaded to improve the models."
                 : "Nothing leaves the device.")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.7))
            Spacer()
        }
    }

    /// The AR switch plus a one-line explanation of what the current
    /// position means, so it's obvious which model produced the length.
    private var measurementModeRow: some View {
        HStack(spacing: 12) {
            Toggle("AR", isOn: $usesAR)
                .fixedSize()
                .foregroundStyle(.white)
            Text(usesAR
                 ? "Length measured by the AR pipeline."
                 : "Length predicted from the photo.")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.7))
            Spacer()
        }
        // Changing modes mid-scan would leave the panel showing a length
        // the other path produced.
        .disabled(scanner.isScanning)
        .onChange(of: usesAR) {
            // The displayed length belongs to the mode that produced it —
            // clear it rather than letting it look like the new mode's output.
            latestOutcome = nil
            estimatedLengthCM = nil
        }
    }

    @ViewBuilder
    private var resultOverlay: some View {
        if let outcome = latestOutcome {
            ResultPanel(
                outcome: outcome,
                lengthText: lengthText,
                lengthSource: usesSizeEstimator ? "FishSizeEstimator" : "AR measurement"
            )
        } else {
            Text("Tap Scan to identify and measure a fish.")
                .font(.subheadline)
                .foregroundStyle(.white)
                .padding(14)
                .frame(maxWidth: .infinity)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private var scanButton: some View {
        Button {
            if usesSizeEstimator {
                // Backstop for the `.task` warm-up above: if the user
                // taps before it finished, this at least overlaps the
                // remaining compile with the capture itself. Concurrent
                // callers share one load, so this is cheap.
                preloadSizeEstimator()
            }
            scanner.captureAndScan()
        } label: {
            Label(scanner.isScanning ? "Scanning…" : "Scan",
                  systemImage: "viewfinder")
                .font(.title3.bold())
                .padding(.horizontal, 36)
                .padding(.vertical, 14)
                .background(.tint, in: Capsule())
                .foregroundStyle(.white)
        }
        // Disabled while the AR session is warming up or a scan is
        // in flight. `scanner.isReady` becomes true on `viewDidAppear`;
        // `isScanning` toggles true/false around each capture.
        .disabled(!scanner.isReady || scanner.isScanning)
    }

    /// The length to display, from whichever path is selected. `nil`
    /// measurements are shown as a dash rather than a fabricated value.
    private var lengthText: String {
        if usesSizeEstimator {
            if isEstimatingLength { return "…" }
            guard let estimatedLengthCM else { return "—" }
            return "\(Int(estimatedLengthCM.rounded())) cm"
        }
        guard let meters = latestOutcome?.measurementMeters else { return "—" }
        return "\(Int((meters * 100).rounded())) cm"
    }

    // MARK: - Handling scan outcomes

    /// Called by `ARScannerView` for every successful scan. The closure
    /// is `async` and runs on the MainActor, so updating SwiftUI state
    /// directly is safe.
    private func handleScan(_ outcome: ARScanOutcome) async {
        latestOutcome = outcome
        estimatedLengthCM = nil

        guard usesSizeEstimator else {
            print("[Example] AR scan:",
                  "\(outcome.topClassification.label) /",
                  outcome.measurementMeters.map { "\(Int(($0 * 100).rounded()))cm" } ?? "no measurement")
            return
        }

        // `performsARMeasurement` is false in this mode, so the outcome
        // carries no length — predict it from the captured photo. Feed
        // the whole image: the model was trained on full frames and
        // pre-cropping to the fish makes it worse.
        isEstimatingLength = true
        defer { isEstimatingLength = false }
        do {
            let centimeters = try await scanner.estimateLengthCentimeters(from: outcome.image)
            estimatedLengthCM = centimeters
            print("[Example] Estimated scan:",
                  "\(outcome.topClassification.label) /",
                  "\(Int(centimeters.rounded()))cm")
        } catch {
            print("[Example] Length estimation failed:", error)
        }
    }

    // MARK: - Model warm-up

    /// A tiny throwaway image used only to trigger the regressor's
    /// one-time Core ML load. The length it predicts is discarded.
    private static let warmupImage: UIImage = {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: 64, height: 64)
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.gray.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }()

    /// Load the `FishSizeEstimator` model ahead of the first real
    /// estimate. Safe to call repeatedly — the controller keeps the
    /// loaded model and callers arriving mid-load join that same load
    /// rather than compiling a second copy.
    private func preloadSizeEstimator() {
        Task {
            _ = try? await scanner.estimateLengthCentimeters(from: Self.warmupImage)
        }
    }
}

// MARK: - Result panel

/// Pulled out into its own view so the ContentView body stays scannable.
/// Displays the top species + measurement prominently and lists the
/// next-best candidates underneath.
private struct ResultPanel: View {
    let outcome: ARScanOutcome
    /// Pre-formatted length, so the panel doesn't need to know which of
    /// the two measurement paths produced it.
    let lengthText: String
    /// Which path that was — worth surfacing in a demo app where the
    /// point is comparing them.
    let lengthSource: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Latest scan")
                    .font(.caption.smallCaps())
                    .foregroundStyle(.white.opacity(0.7))
                HStack(alignment: .firstTextBaseline) {
                    Text(outcome.topClassification.label)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                        .italic()
                    Spacer()
                    Text(lengthText)
                        .font(.title3.monospacedDigit())
                        .foregroundStyle(.white)
                }
                Text(lengthSource)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.6))
            }

            if alternatives.isEmpty == false {
                Divider().overlay(.white.opacity(0.2))

                VStack(alignment: .leading, spacing: 4) {
                    Text("Other candidates")
                        .font(.caption.smallCaps())
                        .foregroundStyle(.white.opacity(0.7))
                    ForEach(alternatives, id: \.label) { candidate in
                        Text("• \(candidate.label)")
                            .font(.subheadline)
                            .italic()
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
            }
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    /// Top-N candidates minus the top match, capped at 3 for readability.
    private var alternatives: ArraySlice<ARClassification> {
        outcome.allClassifications.dropFirst().prefix(3)
    }
}

#Preview {
    // SwiftUI Previews can't host an ARKit session — the preview JIT
    // crashes when ARScannerView tries to spin one up. Run on a real
    // device with `⌘R` instead.
    Text("Run on a real device — previews don't support ARKit.")
        .padding()
}
