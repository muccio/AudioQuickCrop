import AppKit
import SwiftUI

@main
struct AudioQuickCropApp: App {
    var body: some Scene {
        WindowGroup {
            SetupStatusView()
        }
        .windowResizability(.contentSize)
    }
}

private struct SetupStatusView: View {
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "waveform.badge.scissors")
                .font(.system(size: 44, weight: .medium))
                .foregroundStyle(Color.accentColor)

            Text("AudioQuickCrop")
                .font(.title2.bold())

            Text("Finder Quick Action Extension is bundled and ready.\nEnable \"Crop & Convert Audio\" under Extensions → Finder to crop and convert audio files directly from Finder.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Button("Open Extensions Settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.ExtensionsPreferences") {
                    NSWorkspace.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(28)
        .frame(width: 400)
    }
}
