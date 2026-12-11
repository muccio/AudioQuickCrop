import Accelerate
import AVFoundation
import Combine
import Foundation
import UniformTypeIdentifiers

enum OutputFormat: String, CaseIterable, Identifiable {
    case wav
    case mp3
    case m4a
    case alac
    case aiff
    case flac

    var id: String { rawValue }

    var label: String {
        rawValue.uppercased()
    }

    var fileExtension: String {
        switch self {
        case .alac: return "m4a"
        default: return rawValue
        }
    }

    var utType: UTType {
        switch self {
        case .wav: return .wav
        case .mp3: return .mp3
        case .m4a, .alac: return .mpeg4Audio
        case .aiff: return .aiff
        case .flac: return UTType(filenameExtension: "flac") ?? .audio
        }
    }

    var supportsBitrate: Bool {
        self == .mp3 || self == .m4a
    }
}

enum AudioEngineError: LocalizedError {
    case invalidRange
    case bufferAllocationFailed
    case missingChannelData
    case lameInitFailed
    case lameEncodeFailed(Int32)
    case fileWriteFailed

    var errorDescription: String? {
        switch self {
        case .invalidRange: return "Invalid trim time range."
        case .bufferAllocationFailed: return "Failed to allocate audio PCM buffer."
        case .missingChannelData: return "Failed to access float PCM channel data."
        case .lameInitFailed: return "Failed to initialize LAME MP3 encoder."
        case .lameEncodeFailed(let code): return "MP3 encoding failed (code \(code))."
        case .fileWriteFailed: return "Failed to open destination file for writing."
        }
    }
}

enum AudioEngine {
    static func duration(of url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        guard rate > 0 else { return 0 }
        return Double(file.length) / rate
    }

    static func extractPeaks(url: URL, bins: Int = 200) async throws -> [Float] {
        try await Task.detached(priority: .userInitiated) {
            guard bins > 0 else { return [] }
            let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
            let totalFrames = file.length
            guard totalFrames > 0 else {
                return Array(repeating: 0, count: bins)
            }

            let chunkCapacity: AVAudioFrameCount = 65536
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkCapacity) else {
                throw AudioEngineError.bufferAllocationFailed
            }

            let channels = Int(file.processingFormat.channelCount)
            var peaks = Array(repeating: Float(0), count: bins)
            var currentFrame: AVAudioFramePosition = 0

            while currentFrame < totalFrames {
                let remaining = totalFrames - currentFrame
                let toRead = AVAudioFrameCount(min(AVAudioFramePosition(chunkCapacity), remaining))
                try file.read(into: buffer, frameCount: toRead)
                let framesRead = Int(buffer.frameLength)
                if framesRead == 0 { break }

                if let channelData = buffer.floatChannelData {
                    var offset = 0
                    while offset < framesRead {
                        let globalPos = currentFrame + AVAudioFramePosition(offset)
                        let bin = min(bins - 1, max(0, Int((globalPos * Int64(bins)) / totalFrames)))
                        let nextBinStartFrame = ((Int64(bin + 1) * totalFrames) + Int64(bins) - 1) / Int64(bins)
                        let framesInThisBin = max(1, min(framesRead - offset, Int(nextBinStartFrame - globalPos)))

                        for ch in 0..<channels {
                            var localMax: Float = 0
                            vDSP_maxmgv(channelData[ch].advanced(by: offset), 1, &localMax, vDSP_Length(framesInThisBin))
                            if localMax > peaks[bin] {
                                peaks[bin] = localMax
                            }
                        }
                        offset += framesInThisBin
                    }
                }
                currentFrame += AVAudioFramePosition(framesRead)
            }

            var globalMax: Float = 0
            vDSP_maxv(peaks, 1, &globalMax, vDSP_Length(peaks.count))
            if globalMax > 0 {
                for i in peaks.indices {
                    peaks[i] = min(1.0, peaks[i] / globalMax)
                }
            }
            return peaks
        }.value
    }

    static func export(
        src: URL,
        dst: URL,
        start: Double,
        end: Double,
        format: OutputFormat,
        bitrateKbps: Int
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            let inFile = try AVAudioFile(forReading: src, commonFormat: .pcmFormatFloat32, interleaved: false)
            let procFormat = inFile.processingFormat
            let sampleRate = procFormat.sampleRate
            let sourceChannels = Int(procFormat.channelCount)
            let totalFrames = inFile.length

            guard totalFrames > 0, sampleRate > 0, end > start else {
                throw AudioEngineError.invalidRange
            }

            let startFrame = max(0, min(totalFrames, AVAudioFramePosition((start * sampleRate).rounded())))
            let endFrame = max(startFrame, min(totalFrames, AVAudioFramePosition((end * sampleRate).rounded())))
            var remainingFrames = endFrame - startFrame
            guard remainingFrames > 0 else {
                throw AudioEngineError.invalidRange
            }

            inFile.framePosition = startFrame

            let chunkCapacity: AVAudioFrameCount = 65536
            guard let buffer = AVAudioPCMBuffer(pcmFormat: procFormat, frameCapacity: chunkCapacity) else {
                throw AudioEngineError.bufferAllocationFailed
            }

            if FileManager.default.fileExists(atPath: dst.path) {
                try FileManager.default.removeItem(at: dst)
            }

            switch format {
            case .mp3:
                try exportMP3(
                    inFile: inFile,
                    dst: dst,
                    buffer: buffer,
                    chunkCapacity: chunkCapacity,
                    remainingFrames: remainingFrames,
                    sampleRate: Int32(sampleRate.rounded()),
                    sourceChannels: sourceChannels,
                    bitrateKbps: Int32(bitrateKbps)
                )
            case .wav, .aiff, .m4a, .alac, .flac:
                let settings = writerSettings(
                    for: format,
                    sampleRate: sampleRate,
                    channels: sourceChannels,
                    bitrateKbps: bitrateKbps
                )
                let outFile = try AVAudioFile(
                    forWriting: dst,
                    settings: settings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
                while remainingFrames > 0 {
                    try Task.checkCancellation()
                    let toRead = AVAudioFrameCount(min(AVAudioFramePosition(chunkCapacity), remainingFrames))
                    try inFile.read(into: buffer, frameCount: toRead)
                    if buffer.frameLength == 0 { break }
                    try outFile.write(from: buffer)
                    remainingFrames -= AVAudioFramePosition(buffer.frameLength)
                }
            }
        }.value
    }

    private static func writerSettings(
        for format: OutputFormat,
        sampleRate: Double,
        channels: Int,
        bitrateKbps: Int
    ) -> [String: Any] {
        switch format {
        case .wav:
            return [
                AVAudioFileTypeKey: kAudioFileWAVEType,
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
        case .aiff:
            return [
                AVAudioFileTypeKey: kAudioFileAIFFType,
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: true,
                AVLinearPCMIsNonInterleaved: false
            ]
        case .m4a:
            let outChannels = max(1, min(2, channels))
            return [
                AVAudioFileTypeKey: kAudioFileM4AType,
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: outChannels,
                AVEncoderBitRateKey: bitrateKbps * 1000
            ]
        case .alac:
            return [
                AVAudioFileTypeKey: kAudioFileM4AType,
                AVFormatIDKey: kAudioFormatAppleLossless,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitDepthHintKey: 16
            ]
        case .flac:
            return [
                AVAudioFileTypeKey: kAudioFileFLACType,
                AVFormatIDKey: kAudioFormatFLAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels
            ]
        case .mp3:
            return [:]
        }
    }

    private static func exportMP3(
        inFile: AVAudioFile,
        dst: URL,
        buffer: AVAudioPCMBuffer,
        chunkCapacity: AVAudioFrameCount,
        remainingFrames: AVAudioFramePosition,
        sampleRate: Int32,
        sourceChannels: Int,
        bitrateKbps: Int32
    ) throws {
        guard let lame = lame_init() else {
            throw AudioEngineError.lameInitFailed
        }
        defer { lame_close(lame) }

        let outChannels = Int32(max(1, min(2, sourceChannels)))
        lame_set_in_samplerate(lame, sampleRate)
        lame_set_num_channels(lame, outChannels)
        lame_set_mode(lame, outChannels == 1 ? MONO : JOINT_STEREO)
        lame_set_brate(lame, bitrateKbps)
        lame_set_quality(lame, 2)

        guard lame_init_params(lame) >= 0 else {
            throw AudioEngineError.lameInitFailed
        }

        guard FileManager.default.createFile(atPath: dst.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: dst) else {
            throw AudioEngineError.fileWriteFailed
        }
        defer { try? handle.close() }

        let mp3BufSize = Int(Double(chunkCapacity) * 1.25) + 7200
        var mp3Buffer = [UInt8](repeating: 0, count: mp3BufSize)
        var remaining = remainingFrames

        while remaining > 0 {
            try Task.checkCancellation()
            let toRead = AVAudioFrameCount(min(AVAudioFramePosition(chunkCapacity), remaining))
            try inFile.read(into: buffer, frameCount: toRead)
            let frameCount = Int32(buffer.frameLength)
            if frameCount == 0 { break }

            guard let channelData = buffer.floatChannelData else {
                throw AudioEngineError.missingChannelData
            }
            let leftPtr = channelData[0]
            let rightPtr: UnsafePointer<Float>? = outChannels == 2 ? UnsafePointer(channelData[1]) : nil

            let encodedBytes = mp3Buffer.withUnsafeMutableBufferPointer { outPtr -> Int32 in
                lame_encode_buffer_ieee_float(
                    lame,
                    leftPtr,
                    rightPtr,
                    frameCount,
                    outPtr.baseAddress,
                    Int32(mp3BufSize)
                )
            }
            if encodedBytes < 0 {
                throw AudioEngineError.lameEncodeFailed(encodedBytes)
            }
            if encodedBytes > 0 {
                try handle.write(contentsOf: mp3Buffer.prefix(Int(encodedBytes)))
            }
            remaining -= AVAudioFramePosition(frameCount)
        }

        let flushedBytes = mp3Buffer.withUnsafeMutableBufferPointer { outPtr -> Int32 in
            lame_encode_flush(lame, outPtr.baseAddress, Int32(mp3BufSize))
        }
        if flushedBytes < 0 {
            throw AudioEngineError.lameEncodeFailed(flushedBytes)
        }
        if flushedBytes > 0 {
            try handle.write(contentsOf: mp3Buffer.prefix(Int(flushedBytes)))
        }
    }
}

@MainActor
final class PreviewPlayer: ObservableObject {
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: Double = 0

    private var player: AVPlayer?
    private var boundaryToken: Any?
    private var periodicToken: Any?
    private var endObserver: NSObjectProtocol?
    private var startTime: Double = 0
    private var endTime: Double = 0

    func configure(url: URL, start: Double, end: Double) {
        stop()
        let item = AVPlayerItem(url: url)
        let avPlayer = AVPlayer(playerItem: item)
        self.player = avPlayer
        self.startTime = start
        self.endTime = end
        self.currentTime = start
    }

    func toggle(start: Double, end: Double) {
        if isPlaying {
            stop()
        } else {
            play(start: start, end: end)
        }
    }

    func updateBounds(start: Double, end: Double) {
        startTime = start
        endTime = end
        guard isPlaying, let player else {
            currentTime = max(start, min(currentTime, end))
            return
        }
        installBoundaryObserver(on: player, end: end)
        let now = player.currentTime().seconds
        if now < start || now >= end {
            seekToStart(player: player)
        }
    }

    func play(start: Double, end: Double) {
        guard let player, end > start else { return }
        startTime = start
        endTime = end

        removeObservers(from: player)
        installBoundaryObserver(on: player, end: end)

        let interval = CMTime(seconds: 0.03, preferredTimescale: 600)
        periodicToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying else { return }
                let secs = time.seconds
                if secs.isFinite {
                    self.currentTime = secs
                    if secs >= self.endTime {
                        self.seekToStart(player: player)
                    }
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: player.currentItem,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying, let p = self.player else { return }
                self.seekToStart(player: p)
                p.play()
            }
        }

        isPlaying = true
        seekToStart(player: player)
        player.play()
    }

    func stop() {
        if let player {
            player.pause()
            removeObservers(from: player)
        }
        isPlaying = false
        currentTime = startTime
    }

    private func installBoundaryObserver(on player: AVPlayer, end: Double) {
        if let boundaryToken {
            player.removeTimeObserver(boundaryToken)
            self.boundaryToken = nil
        }
        let boundary = CMTime(seconds: end, preferredTimescale: 600)
        boundaryToken = player.addBoundaryTimeObserver(
            forTimes: [NSValue(time: boundary)],
            queue: .main
        ) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isPlaying, let p = self.player else { return }
                self.seekToStart(player: p)
                p.play()
            }
        }
    }

    private func seekToStart(player: AVPlayer) {
        let target = CMTime(seconds: startTime, preferredTimescale: 600)
        currentTime = startTime
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func removeObservers(from player: AVPlayer) {
        if let boundaryToken {
            player.removeTimeObserver(boundaryToken)
            self.boundaryToken = nil
        }
        if let periodicToken {
            player.removeTimeObserver(periodicToken)
            self.periodicToken = nil
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }
}
