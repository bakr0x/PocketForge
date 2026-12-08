import SwiftUI

struct SpikeView: View {
    @EnvironmentObject private var sdk: SDKManager
    @EnvironmentObject private var runner: SpikeRunner
    @State private var shareItem: ShareItem?

    struct ShareItem: Identifiable {
        let id = UUID()
        let url: URL
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("ForgeSpike — Swift frontend spike")
                .font(.headline)
            Text("toolchain: \(String(cString: pf_toolchain_description()))")
            Text("SDK: \(sdkStateText)")
            Text("last run: \(runner.lastGateSummary)")
                .font(.subheadline)

            HStack {
                Button("Run spike build (S0–S3)") {
                    runner.runSpike(sdkURL: sdk.installedSDKURL)
                }
                .buttonStyle(.borderedProminent)
                .disabled(runner.isRunning)

                Button("Diagnostics test") {
                    runner.runDiagnosticsTest(sdkURL: sdk.installedSDKURL)
                }
                .buttonStyle(.bordered)
                .disabled(runner.isRunning)
            }
            HStack {
                Button("Share log") {
                    shareItem = ShareItem(url: runner.logFileURL)
                }
                .buttonStyle(.bordered)
                Button("Share IPA") {
                    if let ipa = runner.producedIPA {
                        shareItem = ShareItem(url: ipa)
                    }
                }
                .buttonStyle(.bordered)
                .disabled(runner.producedIPA == nil)
                if runner.isRunning { ProgressView() }
            }

            Text("After the SDK download, enable airplane mode for the "
                 + "spike run (offline proof). \"Run spike build\" again "
                 + "in the same launch is the S4 reentrancy check.")
                .font(.footnote)
                .foregroundStyle(.secondary)

            ScrollViewReader { proxy in
                ScrollView {
                    Text(runner.logText.isEmpty ? "(log appears here)"
                                                : runner.logText)
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .id("logEnd")
                }
                .onChange(of: runner.logText) {
                    proxy.scrollTo("logEnd", anchor: .bottom)
                }
            }
            .border(Color.secondary.opacity(0.3))
        }
        .padding()
        .sheet(item: $shareItem) { item in
            ShareSheet(url: item.url)
        }
    }

    private var sdkStateText: String {
        switch sdk.state {
        case .notInstalled: return "not installed"
        case .downloading(let p):
            return p >= 0 ? "downloading \(Int(p * 100))%" : "downloading"
        case .verifying: return "verifying"
        case .extracting: return "extracting"
        case .ready(let v): return "ready (SDK \(v))"
        case .failed(let why): return "failed: \(why)"
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController,
                                context: Context) {}
}
