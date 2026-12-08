import SwiftUI

/// First-launch gate: one SDK download, then PocketForge is fully offline.
/// Shows the real size up front and states the privacy promise plainly —
/// this download is the only network operation the app ever performs, and
/// it never uploads anything.
struct SDKSetupView: View {
    @EnvironmentObject private var sdk: SDKManager

    private var downloadSizeText: String {
        ByteCountFormatter.string(
            fromByteCount: sdk.descriptor.archiveBytes, countStyle: .file)
    }

    private var installedSizeText: String {
        ByteCountFormatter.string(
            fromByteCount: sdk.descriptor.extractedBytes, countStyle: .file)
    }

    var body: some View {
        VStack(spacing: 24) {
            Spacer()

            Image(systemName: "hammer.circle")
                .font(.system(size: 64))
                .foregroundStyle(.tint)

            VStack(spacing: 8) {
                Text("One download, then fully offline")
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                Text("PocketForge builds your code entirely on this iPhone. "
                     + "To do that it needs the iOS \(sdk.descriptor.sdkVersion) "
                     + "SDK components — a one-time \(downloadSizeText) download "
                     + "(\(installedSizeText) installed).")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Text("After this, PocketForge needs no network at all. "
                     + "Your code is never uploaded anywhere.")
                    .multilineTextAlignment(.center)
                    .font(.callout.weight(.medium))
            }
            .padding(.horizontal)

            statusSection
                .padding(.horizontal)

            Spacer()
        }
        .padding()
    }

    @ViewBuilder
    private var statusSection: some View {
        switch sdk.state {
        case .notInstalled:
            VStack(spacing: 12) {
                Button {
                    sdk.install()
                } label: {
                    Label("Download SDK (\(downloadSizeText))",
                          systemImage: "arrow.down.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button("Continue without SDK") {
                    sdk.skippedForNow = true
                }
                .font(.callout)
                Text("Import and packaging still work; building needs the SDK.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        case .downloading(let progress):
            VStack(spacing: 12) {
                if progress >= 0 {
                    ProgressView(value: progress) {
                        Text("Downloading SDK… \(Int(progress * 100))%")
                    }
                } else {
                    ProgressView { Text("Downloading SDK…") }
                }
                Button("Cancel", role: .cancel) {
                    sdk.cancelDownload()
                }
                Text("You can leave the app — the download continues, "
                     + "and it resumes if interrupted.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

        case .verifying:
            ProgressView { Text("Verifying download…") }

        case .extracting:
            ProgressView { Text("Installing SDK…") }

        case .ready(let version):
            Label("SDK \(version) installed — fully offline from here.",
                  systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)

        case .failed(let message):
            VStack(spacing: 12) {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                Button {
                    sdk.install()
                } label: {
                    Label("Try Again", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                Button("Continue without SDK") {
                    sdk.skippedForNow = true
                }
                .font(.callout)
            }
        }
    }
}
