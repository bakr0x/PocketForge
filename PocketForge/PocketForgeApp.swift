import SwiftUI

@main
struct PocketForgeApp: App {
    @StateObject private var session = BuildSession()
    @StateObject private var sdk = SDKManager()

    var body: some Scene {
        WindowGroup {
            // First launch: one-time SDK download, then fully offline
            // (docs/SDK_BUNDLE.md). "Continue without SDK" skips the gate;
            // builds then fail honestly until the SDK is installed.
            if sdk.isReady || sdk.skippedForNow {
                mainTabs
            } else {
                SDKSetupView()
                    .environmentObject(sdk)
            }
        }
    }

    private var mainTabs: some View {
        TabView {
            ImportView()
                .tabItem { Label("Import", systemImage: "square.and.arrow.down") }
            ProjectView()
                .tabItem { Label("Project", systemImage: "folder") }
            BuildView()
                .tabItem { Label("Build", systemImage: "hammer") }
            OutputView()
                .tabItem { Label("Output", systemImage: "shippingbox") }
        }
        .environmentObject(session)
        .environmentObject(sdk)
    }
}
