import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct CropView: View {
    let sourceURL: URL
    let onComplete: () -> Void
    let onCancel: () -> Void

    @StateObject private var player = PreviewPlayer()
    @State private var peaks: [Float] = []
    @State private var duration: Double = 0
    @State private var startTime: Double = 0
    @State private var endTime: Double = 0
    @State private var selectedFormat: OutputFormat = .mp3
    @State private var bitrateKbps: Int = 192
    @State private var sourceSampleRate: Double = 44100
    @State private var wavSampleRate: Double? = nil
    @State private var spectrogramSettings = SpectrogramSettings()
    @State private var showSpectrogramSheet = false
    @State private var isLoading = true
    @State private var isExporting = false
    @State private var errorMessage: String?

    private let bitrates = [128, 192, 256, 320]
    private let wavSampleRates: [Double] = [22050, 44100, 48000, 88200, 96000]

    var body: some View {
        VStack(spacing: 12) {
            headerBar

            waveformSection
                .frame(height: 118)

            timecodeBar

            Divider()

            controlsBar
        }
        .padding(16)
        .frame(width: 540, height: 280)
        .task {
            await loadAudio()
        }
        .onDisappear {
            player.stop()
        }
        .sheet(isPresented: $showSpectrogramSheet) {
            SpectrogramSettingsView(
                settings: $spectrogramSettings,
                nyquistHz: max(1000, sourceSampleRate * 0.5)
            )
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform.badge.scissors")
                .foregroundStyle(Color.accentColor)
            Text(sourceURL.lastPathComponent)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(1)
            }
        }
    }

    private var waveformSection: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let height = geo.size.height
            let startRatio = duration > 0 ? CGFloat(startTime / duration) : 0
            let endRatio = duration > 0 ? CGFloat(endTime / duration) : 1
            let startX = startRatio * width
            let endX = endRatio * width

            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(nsColor: .controlBackgroundColor))

                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.accentColor.opacity(0.10))
                    .frame(width: max(0, endX - startX), height: height)
                    .offset(x: startX)

                Canvas { context, size in
                    guard !peaks.isEmpty else { return }
                    let count = peaks.count
                    let step = size.width / CGFloat(count)
                    let barWidth = max(1.2, step * 0.68)
                    let midY = size.height / 2

                    for (index, peak) in peaks.enumerated() {
                        let centerRatio = (CGFloat(index) + 0.5) / CGFloat(count)
                        let inRange = centerRatio >= startRatio && centerRatio <= endRatio
                        let barHeight = max(3, CGFloat(peak) * (size.height - 16))
                        let x = CGFloat(index) * step + (step - barWidth) / 2
                        let rect = CGRect(
                            x: x,
                            y: midY - barHeight / 2,
                            width: barWidth,
                            height: barHeight
                        )
                        let path = Path(roundedRect: rect, cornerRadius: barWidth / 2)
                        context.fill(
                            path,
                            with: .color(inRange ? Color.accentColor : Color.secondary.opacity(0.28))
                        )
                    }

                    if player.isPlaying, duration > 0 {
                        let playX = CGFloat(player.currentTime / duration) * size.width
                        var playhead = Path()
                        playhead.move(to: CGPoint(x: playX, y: 4))
                        playhead.addLine(to: CGPoint(x: playX, y: size.height - 4))
                        context.stroke(playhead, with: .color(.primary.opacity(0.85)), lineWidth: 1.5)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))

                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if duration > 0 {
                    trimHandle(isStart: true, height: height)
                        .position(x: startX, y: height / 2)
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    let minGap = min(0.1, duration * 0.01)
                                    let raw = Double(max(0, min(width, value.location.x)) / width) * duration
                                    startTime = min(raw, max(0, endTime - minGap))
                                    player.updateBounds(start: startTime, end: endTime)
                                }
                        )

                    trimHandle(isStart: false, height: height)
                        .position(x: endX, y: height / 2)
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    let minGap = min(0.1, duration * 0.01)
                                    let raw = Double(max(0, min(width, value.location.x)) / width) * duration
                                    endTime = max(raw, min(duration, startTime + minGap))
                                    player.updateBounds(start: startTime, end: endTime)
                                }
                        )
                }

                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
    }

    private func trimHandle(isStart: Bool, height: CGFloat) -> some View {
        ZStack(alignment: isStart ? .top : .bottom) {
            Rectangle()
                .fill(Color.clear)
                .frame(width: 18, height: height)
                .contentShape(Rectangle())

            Rectangle()
                .fill(Color.accentColor)
                .frame(width: 2.5, height: height)

            RoundedRectangle(cornerRadius: 3)
                .fill(Color.accentColor)
                .frame(width: 10, height: 22)
        }
    }

    private var timecodeBar: some View {
        HStack {
            Label("Start: \(formatTime(startTime))", systemImage: "arrow.right.to.line")
                .font(.caption.monospacedDigit())
            Spacer()
            Text("Length: \(formatTime(max(0, endTime - startTime)))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Spacer()
            Label("End: \(formatTime(endTime))", systemImage: "arrow.left.to.line")
                .font(.caption.monospacedDigit())
        }
    }

    private var controlsBar: some View {
        HStack(spacing: 10) {
            Button {
                player.toggle(start: startTime, end: endTime)
            } label: {
                Label(player.isPlaying ? "Stop" : "Play", systemImage: player.isPlaying ? "stop.fill" : "play.fill")
                    .frame(width: 58)
            }
            .disabled(isLoading || isExporting || duration <= 0)
            .keyboardShortcut(.space, modifiers: [])

            Picker("Format", selection: $selectedFormat) {
                ForEach(OutputFormat.allCases) { fmt in
                    Text(fmt.label).tag(fmt)
                }
            }
            .labelsHidden()
            .frame(width: 86)
            .disabled(isExporting)

            if selectedFormat.supportsBitrate {
                Picker("Bitrate", selection: $bitrateKbps) {
                    ForEach(bitrates, id: \.self) { kbps in
                        Text("\(kbps) kbps").tag(kbps)
                    }
                }
                .labelsHidden()
                .frame(width: 98)
                .disabled(isExporting)
            } else if selectedFormat.supportsSampleRate {
                Picker("Sample Rate", selection: $wavSampleRate) {
                    Text("Orig (\(formatSampleRate(sourceSampleRate)))").tag(Double?.none)
                    ForEach(wavSampleRates, id: \.self) { rate in
                        Text(formatSampleRate(rate)).tag(Double?.some(rate))
                    }
                }
                .labelsHidden()
                .frame(width: 112)
                .disabled(isExporting)
            } else if selectedFormat == .png {
                Button {
                    showSpectrogramSheet = true
                } label: {
                    Label("Properties", systemImage: "slider.horizontal.3")
                }
                .disabled(isExporting)
            }

            Spacer()

            if isExporting {
                ProgressView()
                    .controlSize(.small)
            }

            Button("Cancel") {
                player.stop()
                onCancel()
            }
            .disabled(isExporting)
            .keyboardShortcut(.cancelAction)

            Button("Export") {
                Task { await runExportFlow() }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isLoading || isExporting || endTime <= startTime)
            .keyboardShortcut(.defaultAction)
        }
    }

    private func loadAudio() async {
        do {
            let info = try AudioEngine.audioInfo(of: sourceURL)
            let extracted = try await AudioEngine.extractPeaks(url: sourceURL, bins: 200)
            duration = info.duration
            sourceSampleRate = info.sampleRate > 0 ? info.sampleRate : 44100
            spectrogramSettings.maxFreq = min(20000, sourceSampleRate * 0.5)
            startTime = 0
            endTime = info.duration
            peaks = extracted
            player.configure(url: sourceURL, start: 0, end: info.duration)
            isLoading = false
        } catch {
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }

    @MainActor
    private func runExportFlow() async {
        player.stop()
        errorMessage = nil

        let panel = NSSavePanel()
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        let suffix = selectedFormat == .png ? "_sonogram" : "_crop"
        panel.nameFieldStringValue = "\(baseName)\(suffix).\(selectedFormat.fileExtension)"
        panel.allowedContentTypes = [selectedFormat.utType]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false

        let response: NSApplication.ModalResponse
        if let window = NSApp.keyWindow ?? NSApp.windows.first {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = panel.runModal()
        }

        guard response == .OK, let dstURL = panel.url else { return }

        isExporting = true
        let src = sourceURL
        let s = startTime
        let e = endTime
        let fmt = selectedFormat
        let kbps = bitrateKbps
        let sr = wavSampleRate
        let spec = spectrogramSettings

        do {
            let scoped = dstURL.startAccessingSecurityScopedResource()
            defer {
                if scoped { dstURL.stopAccessingSecurityScopedResource() }
            }
            try await AudioEngine.export(
                src: src,
                dst: dstURL,
                start: s,
                end: e,
                format: fmt,
                bitrateKbps: kbps,
                wavSampleRate: sr,
                spectrogram: spec
            )
            isExporting = false
            onComplete()
        } catch {
            isExporting = false
            errorMessage = error.localizedDescription
        }
    }

    private func formatSampleRate(_ rate: Double) -> String {
        let khz = rate / 1000.0
        if abs(khz.rounded() - khz) < 0.01 {
            return "\(Int(khz.rounded())) kHz"
        }
        return String(format: "%.2f kHz", khz).replacingOccurrences(of: "0 kHz", with: " kHz")
    }

    private func formatTime(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        let totalTenths = Int((clamped * 10).rounded())
        let mins = totalTenths / 600
        let secs = (totalTenths % 600) / 10
        let tenths = totalTenths % 10
        return String(format: "%02d:%02d.%d", mins, secs, tenths)
    }
}

private struct SpectrogramSettingsView: View {
    @Binding var settings: SpectrogramSettings
    let nyquistHz: Double
    @Environment(\.dismiss) private var dismiss

    private let resolutions: [(String, Int, Int)] = [
        ("1200 × 400", 1200, 400),
        ("1920 × 600", 1920, 600),
        ("2400 × 800", 2400, 800),
        ("3840 × 1080", 3840, 1080)
    ]
    private let fftSizes = [512, 1024, 2048, 4096]
    private let dbRanges: [Double] = [60, 80, 100, 120]

    private var resolutionIndex: Binding<Int> {
        Binding(
            get: {
                resolutions.firstIndex(where: { $0.1 == settings.width && $0.2 == settings.height }) ?? 1
            },
            set: { idx in
                settings.width = resolutions[idx].1
                settings.height = resolutions[idx].2
            }
        )
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Label("Sonogram Properties", systemImage: "waveform.path.ecg")
                    .font(.headline)
                Spacer()
                Toggle("Axes & Labels", isOn: $settings.showAxes)
                    .toggleStyle(.checkbox)
            }

            Divider()

            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                GridRow {
                    Text("Resolution")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Picker("", selection: resolutionIndex) {
                        ForEach(resolutions.indices, id: \.self) { i in
                            Text(resolutions[i].0).tag(i)
                        }
                    }
                    .labelsHidden()

                    Text("Color Map")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $settings.colorMap) {
                        ForEach(SpectrogramColorMap.allCases) { map in
                            Text(map.rawValue).tag(map)
                        }
                    }
                    .labelsHidden()
                }

                GridRow {
                    Text("FFT Size")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $settings.fftSize) {
                        ForEach(fftSizes, id: \.self) { size in
                            Text("\(size)").tag(size)
                        }
                    }
                    .labelsHidden()

                    Text("Window")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $settings.windowType) {
                        ForEach(SpectrogramWindow.allCases) { win in
                            Text(win.rawValue).tag(win)
                        }
                    }
                    .labelsHidden()
                }

                GridRow {
                    Text("Freq Scale")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $settings.freqScale) {
                        ForEach(SpectrogramScale.allCases) { scale in
                            Text(scale.rawValue).tag(scale)
                        }
                    }
                    .labelsHidden()

                    Text("Dynamic Range")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $settings.dynamicRangeDb) {
                        ForEach(dbRanges, id: \.self) { db in
                            Text("\(Int(db)) dB").tag(db)
                        }
                    }
                    .labelsHidden()
                }

                GridRow {
                    Text("Min Freq (Hz)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    TextField("20", value: $settings.minFreq, format: .number)
                        .textFieldStyle(.roundedBorder)

                    Text("Max Freq (Hz)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    TextField("20000", value: $settings.maxFreq, format: .number)
                        .textFieldStyle(.roundedBorder)
                }
            }

            Divider()

            HStack {
                Button("Reset") {
                    settings = SpectrogramSettings(maxFreq: min(20000, nyquistHz))
                }
                Spacer()
                Button("Done") {
                    settings.minFreq = max(10, min(settings.minFreq, nyquistHz * 0.8))
                    settings.maxFreq = max(settings.minFreq + 50, min(settings.maxFreq, nyquistHz))
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 470, height: 244)
    }
}
