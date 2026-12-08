import SwiftUI

/// Throwaway spike app (docs/SWIFT_SPIKE_PLAN.md §3): one screen, no
/// navigation, no settings. Its only job is trustworthy measurements.
/// Reuses the real SDKManager + setup view so the spike exercises the
/// actual SDK download flow, not a parallel one.
@main
struct ForgeSpikeApp: App {
    @StateObject private var sdk = SDKManager()
    @StateObject private var runner = SpikeRunner()

    var body: some Scene {
        WindowGroup {
            if sdk.isReady || sdk.skippedForNow {
                SpikeView()
                    .environmentObject(sdk)
                    .environmentObject(runner)
            } else {
                SDKSetupView()
                    .environmentObject(sdk)
            }
        }
    }
}
