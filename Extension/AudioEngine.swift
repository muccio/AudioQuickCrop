import Accelerate
import AVFoundation
import Combine
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum OutputFormat: String, CaseIterable, Identifiable {
    case wav
    case mp3
    case m4a
    case alac
    case aiff
    case flac
    case png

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
        case .png: return .png
        }
    }

    var supportsBitrate: Bool {
        self == .mp3 || self == .m4a
    }

    var supportsSampleRate: Bool {
        self == .wav
    }
}

enum SpectrogramWindow: String, CaseIterable, Identifiable {
    case hann = "Hann"
    case hamming = "Hamming"
    case blackman = "Blackman"

    var id: String { rawValue }
}

enum SpectrogramScale: String, CaseIterable, Identifiable {
    case logarithmic = "Log"
    case linear = "Linear"

    var id: String { rawValue }
}

enum SpectrogramColorMap: String, CaseIterable, Identifiable {
    case inferno = "Inferno"
    case magma = "Magma"
    case viridis = "Viridis"
    case classic = "Classic"
    case grayscale = "Grayscale"

    var id: String { rawValue }
}

struct SpectrogramSettings: Equatable {
    var width: Int = 1920
    var height: Int = 600
    var fftSize: Int = 2048
    var windowType: SpectrogramWindow = .hann
    var freqScale: SpectrogramScale = .logarithmic
    var minFreq: Double = 20
    var maxFreq: Double = 20000
    var dynamicRangeDb: Double = 80
    var colorMap: SpectrogramColorMap = .inferno
    var showAxes: Bool = true
}

enum AudioEngineError: LocalizedError {
    case invalidRange
    case bufferAllocationFailed
    case missingChannelData
    case lameInitFailed
    case lameEncodeFailed(Int32)
    case fileWriteFailed
    case converterInitFailed
    case spectrogramFailed

    var errorDescription: String? {
        switch self {
        case .invalidRange: return "Invalid trim time range."
        case .bufferAllocationFailed: return "Failed to allocate audio PCM buffer."
        case .missingChannelData: return "Failed to access float PCM channel data."
        case .lameInitFailed: return "Failed to initialize LAME MP3 encoder."
        case .lameEncodeFailed(let code): return "MP3 encoding failed (code \(code))."
        case .fileWriteFailed: return "Failed to open destination file for writing."
        case .converterInitFailed: return "Failed to initialize sample rate converter."
        case .spectrogramFailed: return "Failed to render PNG spectrogram."
        }
    }
}

enum AudioEngine {
    static func audioInfo(of url: URL) throws -> (duration: Double, sampleRate: Double) {
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        guard rate > 0 else { return (0, 0) }
        return (Double(file.length) / rate, rate)
    }

    static func duration(of url: URL) throws -> Double {
        try audioInfo(of: url).duration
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
        bitrateKbps: Int,
        wavSampleRate: Double? = nil,
        spectrogram: SpectrogramSettings = SpectrogramSettings()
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
            case .png:
                try exportSpectrogram(
                    inFile: inFile,
                    dst: dst,
                    buffer: buffer,
                    chunkCapacity: chunkCapacity,
                    totalSelectedFrames: remainingFrames,
                    sampleRate: sampleRate,
                    sourceChannels: sourceChannels,
                    startSeconds: Double(startFrame) / sampleRate,
                    endSeconds: Double(endFrame) / sampleRate,
                    settings: spectrogram
                )
            case .wav:
                let targetRate = wavSampleRate ?? sampleRate
                let settings = writerSettings(
                    for: .wav,
                    sampleRate: targetRate,
                    channels: sourceChannels,
                    bitrateKbps: bitrateKbps
                )
                let outFile = try AVAudioFile(
                    forWriting: dst,
                    settings: settings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
                if abs(targetRate - sampleRate) < 0.5 {
                    while remainingFrames > 0 {
                        try Task.checkCancellation()
                        let toRead = AVAudioFrameCount(min(AVAudioFramePosition(chunkCapacity), remainingFrames))
                        try inFile.read(into: buffer, frameCount: toRead)
                        if buffer.frameLength == 0 { break }
                        try outFile.write(from: buffer)
                        remainingFrames -= AVAudioFramePosition(buffer.frameLength)
                    }
                } else {
                    try exportResampled(
                        inFile: inFile,
                        outFile: outFile,
                        srcFormat: procFormat,
                        dstFormat: outFile.processingFormat,
                        srcBuffer: buffer,
                        chunkCapacity: chunkCapacity,
                        remainingFrames: remainingFrames
                    )
                }
            case .aiff, .m4a, .alac, .flac:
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

    private static func exportResampled(
        inFile: AVAudioFile,
        outFile: AVAudioFile,
        srcFormat: AVAudioFormat,
        dstFormat: AVAudioFormat,
        srcBuffer: AVAudioPCMBuffer,
        chunkCapacity: AVAudioFrameCount,
        remainingFrames: AVAudioFramePosition
    ) throws {
        guard let converter = AVAudioConverter(from: srcFormat, to: dstFormat) else {
            throw AudioEngineError.converterInitFailed
        }
        let ratio = dstFormat.sampleRate / srcFormat.sampleRate
        let dstCapacity = AVAudioFrameCount(max(4096, Int((Double(chunkCapacity) * ratio).rounded(.up)) + 1024))
        guard let dstBuffer = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: dstCapacity) else {
            throw AudioEngineError.bufferAllocationFailed
        }

        var remaining = remainingFrames
        var readError: Error?
        var finished = false

        while !finished {
            try Task.checkCancellation()
            dstBuffer.frameLength = 0
            var convError: NSError?

            let status = converter.convert(to: dstBuffer, error: &convError) { inNumPackets, outStatus in
                if remaining <= 0 {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let toRead = AVAudioFrameCount(min(AVAudioFramePosition(min(inNumPackets, chunkCapacity)), remaining))
                do {
                    try inFile.read(into: srcBuffer, frameCount: toRead)
                } catch {
                    readError = error
                    outStatus.pointee = .endOfStream
                    return nil
                }
                if srcBuffer.frameLength == 0 {
                    remaining = 0
                    outStatus.pointee = .endOfStream
                    return nil
                }
                remaining -= AVAudioFramePosition(srcBuffer.frameLength)
                outStatus.pointee = .haveData
                return srcBuffer
            }

            if let readError { throw readError }
            if let convError { throw convError }

            if dstBuffer.frameLength > 0 {
                try outFile.write(from: dstBuffer)
            }
            if status == .endOfStream || status == .error {
                finished = true
            }
        }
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
        case .mp3, .png:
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

    private static func exportSpectrogram(
        inFile: AVAudioFile,
        dst: URL,
        buffer: AVAudioPCMBuffer,
        chunkCapacity: AVAudioFrameCount,
        totalSelectedFrames: AVAudioFramePosition,
        sampleRate: Double,
        sourceChannels: Int,
        startSeconds: Double,
        endSeconds: Double,
        settings: SpectrogramSettings
    ) throws {
        let totalWidth = max(320, settings.width)
        let totalHeight = max(200, settings.height)
        let fftSize = [512, 1024, 2048, 4096].contains(settings.fftSize) ? settings.fftSize : 2048
        let halfN = fftSize / 2
        let log2n = vDSP_Length(log2(Double(fftSize)))

        let leftMargin = settings.showAxes ? 58 : 0
        let rightMargin = settings.showAxes ? 16 : 0
        let topMargin = settings.showAxes ? 14 : 0
        let bottomMargin = settings.showAxes ? 28 : 0

        let plotWidth = max(64, totalWidth - leftMargin - rightMargin)
        let plotHeight = max(64, totalHeight - topMargin - bottomMargin)

        guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            throw AudioEngineError.spectrogramFailed
        }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        var window = [Float](repeating: 0, count: fftSize)
        switch settings.windowType {
        case .hann:
            vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        case .hamming:
            vDSP_hamm_window(&window, vDSP_Length(fftSize), 0)
        case .blackman:
            vDSP_blkman_window(&window, vDSP_Length(fftSize), 0)
        }

        let nyquist = sampleRate * 0.5
        let minF = max(10.0, min(settings.minFreq, nyquist * 0.9))
        let maxF = max(minF + 10.0, min(settings.maxFreq, nyquist))
        let dynRange = Float(max(20.0, settings.dynamicRangeDb))
        let lut = spectrogramLUT(for: settings.colorMap)

        var yBinLow = [Int](repeating: 0, count: plotHeight)
        var yBinHigh = [Int](repeating: 0, count: plotHeight)
        var yBinFrac = [Float](repeating: 0, count: plotHeight)
        let logMin = log10(minF)
        let logMax = log10(maxF)

        for row in 0..<plotHeight {
            let normY = Double(plotHeight - 1 - row) / Double(max(1, plotHeight - 1))
            let freq: Double
            switch settings.freqScale {
            case .logarithmic:
                freq = pow(10.0, logMin + normY * (logMax - logMin))
            case .linear:
                freq = minF + normY * (maxF - minF)
            }
            let exactBin = max(0.0, min(Double(halfN - 1), freq * Double(fftSize) / sampleRate))
            let low = Int(floor(exactBin))
            let high = min(halfN - 1, low + 1)
            yBinLow[row] = low
            yBinHigh[row] = high
            yBinFrac[row] = Float(exactBin - Double(low))
        }

        var pixels = [UInt8](repeating: 0, count: totalWidth * totalHeight * 4)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels[i] = 14
            pixels[i + 1] = 14
            pixels[i + 2] = 18
            pixels[i + 3] = 255
        }

        var monoRing = [Float]()
        monoRing.reserveCapacity(Int(chunkCapacity) + fftSize)
        var ringBaseFrame: AVAudioFramePosition = 0
        var framesReadSoFar: AVAudioFramePosition = 0

        var windowed = [Float](repeating: 0, count: fftSize)
        var realp = [Float](repeating: 0, count: halfN)
        var imagp = [Float](repeating: 0, count: halfN)
        var magSq = [Float](repeating: 0, count: halfN)
        var dbBins = [Float](repeating: 0, count: halfN)

        let maxStartOffset = max(0, totalSelectedFrames - AVAudioFramePosition(fftSize))
        let normFactor = Float(fftSize * fftSize) * 0.25

        var nextCol = 0
        func targetFrame(for col: Int) -> AVAudioFramePosition {
            if plotWidth <= 1 || maxStartOffset == 0 { return 0 }
            return AVAudioFramePosition((Double(col) / Double(plotWidth - 1)) * Double(maxStartOffset))
        }

        while nextCol < plotWidth {
            try Task.checkCancellation()
            let neededStart = targetFrame(for: nextCol)
            let neededEnd = neededStart + AVAudioFramePosition(fftSize)

            while ringBaseFrame + AVAudioFramePosition(monoRing.count) < neededEnd && framesReadSoFar < totalSelectedFrames {
                let remaining = totalSelectedFrames - framesReadSoFar
                let toRead = AVAudioFrameCount(min(AVAudioFramePosition(chunkCapacity), remaining))
                try inFile.read(into: buffer, frameCount: toRead)
                let readCount = Int(buffer.frameLength)
                if readCount == 0 { break }
                guard let channelData = buffer.floatChannelData else {
                    throw AudioEngineError.missingChannelData
                }

                let startIdx = monoRing.count
                monoRing.append(contentsOf: repeatElement(0, count: readCount))
                let chCount = max(1, sourceChannels)
                let invCh = 1.0 / Float(chCount)
                for i in 0..<readCount {
                    var sum: Float = 0
                    for ch in 0..<chCount {
                        sum += channelData[ch][i]
                    }
                    monoRing[startIdx + i] = sum * invCh
                }
                framesReadSoFar += AVAudioFramePosition(readCount)
            }

            // Pad with zeros if source selection is shorter than fftSize
            if framesReadSoFar >= totalSelectedFrames && ringBaseFrame + AVAudioFramePosition(monoRing.count) < neededEnd {
                let padCount = Int(neededEnd - (ringBaseFrame + AVAudioFramePosition(monoRing.count)))
                if padCount > 0 {
                    monoRing.append(contentsOf: repeatElement(0, count: padCount))
                }
            }

            while nextCol < plotWidth {
                let colStart = targetFrame(for: nextCol)
                let colEnd = colStart + AVAudioFramePosition(fftSize)
                guard colEnd <= ringBaseFrame + AVAudioFramePosition(monoRing.count) else { break }

                let localStart = Int(colStart - ringBaseFrame)
                monoRing.withUnsafeBufferPointer { srcPtr in
                    vDSP_vmul(srcPtr.baseAddress!.advanced(by: localStart), 1, window, 1, &windowed, 1, vDSP_Length(fftSize))
                }

                realp.withUnsafeMutableBufferPointer { rPtr in
                    imagp.withUnsafeMutableBufferPointer { iPtr in
                        var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                        windowed.withUnsafeBufferPointer { wPtr in
                            wPtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: halfN) { cPtr in
                                vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(halfN))
                            }
                        }
                        vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                        vDSP_zvmags(&split, 1, &magSq, 1, vDSP_Length(halfN))
                    }
                }

                for b in 0..<halfN {
                    let db = 10.0 * log10f(max(magSq[b] / normFactor, 1e-12))
                    dbBins[b] = max(0, min(1, (db + dynRange) / dynRange))
                }

                let pxX = leftMargin + nextCol
                for row in 0..<plotHeight {
                    let low = yBinLow[row]
                    let high = yBinHigh[row]
                    let frac = yBinFrac[row]
                    let val = dbBins[low] + (dbBins[high] - dbBins[low]) * frac
                    let lutIdx = min(255, max(0, Int((val * 255.0).rounded()))) * 4
                    let pxY = topMargin + row
                    let dstIdx = (pxY * totalWidth + pxX) * 4
                    pixels[dstIdx] = lut[lutIdx]
                    pixels[dstIdx + 1] = lut[lutIdx + 1]
                    pixels[dstIdx + 2] = lut[lutIdx + 2]
                    pixels[dstIdx + 3] = 255
                }

                nextCol += 1
            }

            if nextCol < plotWidth {
                let nextNeeded = targetFrame(for: nextCol)
                let drop = Int(nextNeeded - ringBaseFrame)
                if drop > 0 && drop < monoRing.count {
                    monoRing.removeFirst(drop)
                    ringBaseFrame += AVAudioFramePosition(drop)
                }
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = pixels.withUnsafeMutableBytes({ ptr -> CGContext? in
            CGContext(
                data: ptr.baseAddress,
                width: totalWidth,
                height: totalHeight,
                bitsPerComponent: 8,
                bytesPerRow: totalWidth * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            )
        }) else {
            throw AudioEngineError.spectrogramFailed
        }

        if settings.showAxes {
            drawSpectrogramAxes(
                ctx: ctx,
                totalWidth: totalWidth,
                totalHeight: totalHeight,
                leftMargin: leftMargin,
                rightMargin: rightMargin,
                topMargin: topMargin,
                bottomMargin: bottomMargin,
                minF: minF,
                maxF: maxF,
                scale: settings.freqScale,
                startSeconds: startSeconds,
                endSeconds: endSeconds
            )
        }

        guard let cgImage = ctx.makeImage(),
              let destination = CGImageDestinationCreateWithURL(dst as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw AudioEngineError.spectrogramFailed
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw AudioEngineError.spectrogramFailed
        }
    }

    private static func drawSpectrogramAxes(
        ctx: CGContext,
        totalWidth: Int,
        totalHeight: Int,
        leftMargin: Int,
        rightMargin: Int,
        topMargin: Int,
        bottomMargin: Int,
        minF: Double,
        maxF: Double,
        scale: SpectrogramScale,
        startSeconds: Double,
        endSeconds: Double
    ) {
        let plotW = CGFloat(totalWidth - leftMargin - rightMargin)
        let plotH = CGFloat(totalHeight - topMargin - bottomMargin)
        let plotLeft = CGFloat(leftMargin)
        let plotBottom = CGFloat(bottomMargin)

        ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.25))
        ctx.setLineWidth(1)
        ctx.stroke(CGRect(x: plotLeft, y: plotBottom, width: plotW, height: plotH))

        let font = CTFontCreateWithName("Menlo" as CFString, 11, nil)
        let textColor = CGColor(red: 0.85, green: 0.87, blue: 0.90, alpha: 1)

        func drawText(_ str: String, x: CGFloat, y: CGFloat, alignRight: Bool = false) {
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): textColor
            ]
            let attrStr = NSAttributedString(string: str, attributes: attrs)
            let line = CTLineCreateWithAttributedString(attrStr)
            let bounds = CTLineGetBoundsWithOptions(line, [])
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: alignRight ? x - bounds.width : x, y: y)
            CTLineDraw(line, ctx)
        }

        let freqTicks: [Double] = scale == .logarithmic
            ? [20, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000].filter { $0 >= minF && $0 <= maxF }
            : (0...5).map { minF + (maxF - minF) * Double($0) / 5.0 }

        let logMin = log10(minF)
        let logMax = log10(maxF)
        for f in freqTicks {
            let norm = scale == .logarithmic
                ? (log10(f) - logMin) / max(0.0001, logMax - logMin)
                : (f - minF) / max(0.0001, maxF - minF)
            let y = plotBottom + CGFloat(norm) * plotH
            ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.14))
            ctx.move(to: CGPoint(x: plotLeft - 4, y: y))
            ctx.addLine(to: CGPoint(x: plotLeft + plotW, y: y))
            ctx.strokePath()

            let label = f >= 1000 ? String(format: "%.1fk", f / 1000.0).replacingOccurrences(of: ".0k", with: "k") : "\(Int(f.rounded()))"
            drawText(label, x: plotLeft - 7, y: y - 4, alignRight: true)
        }

        let timeSteps = 6
        for i in 0...timeSteps {
            let frac = Double(i) / Double(timeSteps)
            let t = startSeconds + (endSeconds - startSeconds) * frac
            let x = plotLeft + CGFloat(frac) * plotW
            ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.14))
            ctx.move(to: CGPoint(x: x, y: plotBottom - 4))
            ctx.addLine(to: CGPoint(x: x, y: plotBottom))
            ctx.strokePath()

            let totalTenths = Int((max(0, t) * 10).rounded())
            let mins = totalTenths / 600
            let secs = (totalTenths % 600) / 10
            let tenths = totalTenths % 10
            let label = String(format: "%02d:%02d.%d", mins, secs, tenths)
            let xOffset: CGFloat = (i == timeSteps) ? -42 : (i == 0 ? 0 : -18)
            drawText(label, x: x + xOffset, y: 8)
        }
    }

    private static func spectrogramLUT(for map: SpectrogramColorMap) -> [UInt8] {
        let stops: [(Float, Float, Float)]
        switch map {
        case .inferno:
            stops = [(0.0, 0.0, 0.02), (0.26, 0.04, 0.41), (0.58, 0.15, 0.40), (0.87, 0.32, 0.23), (0.99, 0.65, 0.04), (0.99, 1.0, 0.64)]
        case .magma:
            stops = [(0.0, 0.0, 0.02), (0.23, 0.06, 0.44), (0.55, 0.16, 0.51), (0.87, 0.29, 0.41), (0.99, 0.62, 0.43), (0.99, 0.99, 0.75)]
        case .viridis:
            stops = [(0.27, 0.0, 0.33), (0.26, 0.26, 0.53), (0.16, 0.47, 0.56), (0.13, 0.66, 0.52), (0.48, 0.82, 0.32), (0.99, 0.91, 0.15)]
        case .classic:
            stops = [(0.0, 0.0, 0.05), (0.0, 0.12, 0.55), (0.0, 0.75, 0.85), (0.2, 0.92, 0.25), (0.98, 0.85, 0.0), (1.0, 0.15, 0.05)]
        case .grayscale:
            stops = [(0.0, 0.0, 0.0), (0.5, 0.5, 0.5), (1.0, 1.0, 1.0)]
        }

        var lut = [UInt8](repeating: 0, count: 256 * 4)
        let segs = stops.count - 1
        for i in 0..<256 {
            let t = Float(i) / 255.0
            let scaled = t * Float(segs)
            let idx = min(segs - 1, Int(scaled))
            let local = scaled - Float(idx)
            let a = stops[idx]
            let b = stops[idx + 1]
            let r = a.0 + (b.0 - a.0) * local
            let g = a.1 + (b.1 - a.1) * local
            let bl = a.2 + (b.2 - a.2) * local
            lut[i * 4] = UInt8(max(0, min(255, (r * 255).rounded())))
            lut[i * 4 + 1] = UInt8(max(0, min(255, (g * 255).rounded())))
            lut[i * 4 + 2] = UInt8(max(0, min(255, (bl * 255).rounded())))
            lut[i * 4 + 3] = 255
        }
        return lut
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
