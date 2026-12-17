import Foundation
@preconcurrency import AVFoundation   // AVAudioConverterInputBlock is called synchronously; SDK lacks annotations
import CoreAudio
import Accelerate

/// A raw capture: mono samples at the hardware rate. Resample + silence-trim via
/// `AudioCaptureService.finalize(_:)` — split out so the heavy passes can run off
/// the main thread instead of stalling the hotkey-release path.
public struct RawTake: Sendable {
    public let samples: [Float]
    public let sampleRate: Double
    public var hasGap = false
    public var isEmpty: Bool { samples.isEmpty }

    /// Every sample is exactly zero: a muted or disconnected input, not a quiet room.
    /// Quiet nonzero audio is real and goes to whisper; this is not a voice detector.
    public var isDigitalSilence: Bool {
        guard !samples.isEmpty else { return false }
        var peak: Float = 0
        samples.withUnsafeBufferPointer { vDSP_maxmgv($0.baseAddress!, 1, &peak, vDSP_Length($0.count)) }
        return peak == 0
    }
}

/// Microphone capture via AVAudioEngine. Captures at the hardware rate, downmixes
/// to mono in the tap, then resamples the whole take to 16 kHz and trims silence
/// in finalize() — matching the Windows pipeline (NAudio WaveIn → 16 kHz mono float).
/// @unchecked: hwSamples is lock-guarded, scratch is confined to the tap thread,
/// start/stop/cancel/isRecording are called from the main actor only.
public final class AudioCaptureService: @unchecked Sendable {
    /// Peak level [0, 1] per buffer, delivered on the main queue for the overlay meter.
    public var onLevel: ((Float) -> Void)?

    public private(set) var isRecording = false

    private var engine = AVAudioEngine()
    private var explicitInput = false
    private let lock = NSLock()
    private var hwSamples: [Float] = []     // mono @ hardware rate
    private var hwSampleRate: Double = 48000
    private var scratch: [Float] = []
    private var latestLevel: Float = 0
    private var nextSample: AVAudioFramePosition?
    private var gap = false
    private var meterQueued = false
    /// Bumped on every start(). The tap closure captures its generation and a callback
    /// from a retired tap (a buffer still in flight when stop() removed it) is dropped,
    /// so it can never append the previous take's audio to the next one.
    private var generation = 0

    public init() {}

    /// Start capturing. `deviceID` selects a specific input (nil = system default).
    public func start(deviceID: AudioDeviceID? = nil, levelOnly: Bool = false) throws {
        guard !isRecording else { throw AudioError.alreadyRecording }
        if explicitInput && deviceID == nil {
            // A previously pinned audio unit does not follow the system default.
            engine = AVAudioEngine()
            explicitInput = false
        }
        let input = engine.inputNode
        if let deviceID {
            guard let unit = input.audioUnit else { throw AudioError.unavailable }
            var dev = deviceID
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                              kAudioUnitScope_Global, 0, &dev, UInt32(MemoryLayout<AudioDeviceID>.size))
            guard status == noErr else { throw AudioError.unavailable }
            explicitInput = true
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw AudioError.unavailable }
        lock.lock()
        nextSample = nil
        gap = false
        hwSampleRate = format.sampleRate
        hwSamples = []
        if !levelOnly { hwSamples.reserveCapacity(Int(hwSampleRate * 30)) }
        generation &+= 1
        let gen = generation
        lock.unlock()
        // 2048 frames (~43 ms at 48 kHz): the most audio a stop() can leave in flight.
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, time in
            self?.consume(buffer, time: time, generation: gen, levelOnly: levelOnly)
        }
        engine.prepare()
        do { try engine.start() }
        catch {
            input.removeTap(onBus: 0)
            engine.stop()
            lock.withLock { generation &+= 1; hwSamples = [] }
            throw error
        }
        lock.withLock { isRecording = true }
        Log.info("Recording started @ \(Int(hwSampleRate)) Hz, \(format.channelCount)ch")
    }

    /// Stop and return the raw mono take at the hardware rate. Cheap — no resample
    /// or trim here, so the caller's UI can update immediately; run finalize(_:) on
    /// a background thread to get the 16 kHz trimmed samples.
    @discardableResult
    public func stop() -> RawTake {
        guard isRecording else { return RawTake(samples: [], sampleRate: hwSampleRate) }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()

        // Hand the backing buffer to the take and drop ours: frees the reservation
        // while idle instead of keeping it resident between takes. Retire the tap
        // generation at the same time so a buffer still in flight is dropped.
        lock.lock(); isRecording = false; let mono = hwSamples; hwSamples = []; generation &+= 1; lock.unlock()
        Log.info("Recording stopped: \(String(format: "%.2f", Double(mono.count) / hwSampleRate))s raw @ \(Int(hwSampleRate)) Hz")
        return RawTake(samples: mono, sampleRate: hwSampleRate, hasGap: gap)
    }

    /// Resample a raw take to 16 kHz mono, auto-level it, and trim silence. CPU-bound
    /// over the whole take — call off the main thread. Gain runs BEFORE the trim so the
    /// fixed RMS threshold sees normalized audio — a quiet mic otherwise gets real
    /// speech trimmed away as "silence".
    public static func finalize(_ take: RawTake) -> [Float] {
        let (leveled, gain) = leveledSamples(take)
        let trimmed = trimSilence(leveled)
        Log.info("Take finalized: \(trimmed.count) samples (\(String(format: "%.2f", Double(trimmed.count)/16000))s"
            + (gain > 1 ? String(format: ", gain %.1f×)", gain) : ")"))
        return trimmed
    }

    private static func leveledSamples(_ take: RawTake) -> ([Float], Float) {
        let resampled = resampleTo16k(take.samples, from: take.sampleRate)
        if UserDefaults.standard.bool(forKey: "disableAutoGain") { return (resampled, 1) }
        return autoGain(resampled)
    }

    /// The raw mic can look quiet before gain boosts its signal. Never start a
    /// speculative decode until the final trim has a full 200 ms safety margin
    /// plus a window clear of the resampler's end effects.
    static func pauseCandidate(_ take: RawTake) -> (samples: [Float], threshold: Float) {
        let (leveled, gain) = leveledSamples(take)
        let threshold: Float = 0.01 / gain
        let end = voicedEnd(leveled)
        guard end > 0, leveled.count - end >= margin + window else { return ([], threshold) }
        return (trimSilence(leveled), threshold)
    }

    public func cancel() {
        guard isRecording else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        lock.lock(); isRecording = false; hwSamples = []; generation &+= 1; lock.unlock()
    }

    private enum AudioError: LocalizedError {
        case alreadyRecording, unavailable
        var errorDescription: String? {
            self == .alreadyRecording ? "Already recording." : "Check the selected microphone."
        }
    }

    /// Examine 100 ms RMS windows in place. Copy the full buffer only on a
    /// pause transition, never on a routine poll or on the real-time tap.
    func quietTail(windows: Int, threshold: Float) -> Bool? {
        lock.withLock {
            guard isRecording else { return nil }
            return Self.hasQuietTail(hwSamples, sampleRate: hwSampleRate, windows: windows, threshold: threshold)
        }
    }

    static func hasQuietTail(_ samples: [Float], sampleRate: Double, windows: Int, threshold: Float = 0.01) -> Bool {
        let width = Int(sampleRate / 10)
        guard windows > 0, width > 0, samples.count >= Int(sampleRate) + width * windows else { return false }
        return samples.withUnsafeBufferPointer { buf in
            for i in 1...windows {
                var rms: Float = 0
                vDSP_rmsqv(buf.baseAddress! + (buf.count - width * i), 1, &rms, vDSP_Length(width))
                if rms > threshold { return false }
            }
            return true
        }
    }

    func snapshot() -> RawTake {
        lock.withLock {
            let copy = hwSamples.withUnsafeBufferPointer { Array($0) }
            return RawTake(samples: copy, sampleRate: hwSampleRate)
        }
    }

    // MARK: Tap

    private func consume(_ buffer: AVAudioPCMBuffer, time: AVAudioTime, generation gen: Int, levelOnly: Bool) {
        guard let channels = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        let chCount = Int(buffer.format.channelCount)
        guard frames > 0, chCount > 0 else { return }
        lock.lock()
        guard gen == generation else { lock.unlock(); return }
        if time.isSampleTimeValid {
            if let nextSample, time.sampleTime > nextSample + 1 { gap = true }
            nextSample = time.sampleTime + Int64(frames)
        }
        var peak: Float = 0
        func process(_ src: UnsafePointer<Float>) {
            vDSP_maxmgv(src, 1, &peak, vDSP_Length(frames))
            if !levelOnly { hwSamples.append(contentsOf: UnsafeBufferPointer(start: src, count: frames)) }
        }
        if chCount == 1 {
            process(channels[0])
        } else {
            if scratch.count < frames { scratch = [Float](repeating: 0, count: frames) }
            scratch.withUnsafeMutableBufferPointer { dst in
                for i in 0..<frames {
                    var sum: Float = 0
                    for c in 0..<chCount { sum += channels[c][i] }
                    dst[i] = sum / Float(chCount)
                }
                process(dst.baseAddress!)
            }
        }
        latestLevel = min(1, meterQueued ? max(latestLevel, peak) : peak)
        let enqueue = !meterQueued
        meterQueued = true
        lock.unlock()
        guard enqueue else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let level = self.lock.withLock {
                self.meterQueued = false
                return self.latestLevel
            }
            guard self.generation == gen, self.isRecording else { return }
            self.onLevel?(level)
        }
    }

    // MARK: Resample

    private static func resampleTo16k(_ samples: [Float], from rate: Double) -> [Float] {
        if samples.isEmpty { return [] }
        if abs(rate - 16000) < 1 { return samples }
        guard
            let srcFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
            let dstFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
            let inBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: AVAudioFrameCount(samples.count)),
            let converter = AVAudioConverter(from: srcFormat, to: dstFormat)
        else { return linearResample(samples, from: rate) }

        inBuf.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            inBuf.floatChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }
        let outCapacity = AVAudioFrameCount(Double(samples.count) * 16000 / rate) + 4096
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: outCapacity) else {
            return linearResample(samples, from: rate)
        }
        // The input block is invoked synchronously inside convert(), but its type is
        // @Sendable — box the one-shot state instead of mutating a captured var.
        final class InputFeed: @unchecked Sendable {
            var fed = false
            let buf: AVAudioPCMBuffer
            init(_ buf: AVAudioPCMBuffer) { self.buf = buf }
        }
        let feed = InputFeed(inBuf)
        var err: NSError?
        converter.convert(to: outBuf, error: &err) { _, status in
            if feed.fed { status.pointee = .endOfStream; return nil }
            feed.fed = true; status.pointee = .haveData; return feed.buf
        }
        if let err { Log.warning("AVAudioConverter failed: \(err); falling back"); return linearResample(samples, from: rate) }
        let ptr = outBuf.floatChannelData![0]
        return Array(UnsafeBufferPointer(start: ptr, count: Int(outBuf.frameLength)))
    }

    /// Fallback linear resampler if AVAudioConverter is unavailable.
    private static func linearResample(_ samples: [Float], from rate: Double) -> [Float] {
        let ratio = 16000 / rate
        let outCount = Int(Double(samples.count) * ratio)
        guard outCount > 1 else { return samples }
        var out = [Float](repeating: 0, count: outCount)
        for i in 0..<outCount {
            let srcPos = Double(i) / ratio
            let idx = Int(srcPos)
            let frac = Float(srcPos - Double(idx))
            let a = samples[min(idx, samples.count - 1)]
            let b = samples[min(idx + 1, samples.count - 1)]
            out[i] = a + (b - a) * frac
        }
        return out
    }

    // MARK: Auto-gain (boost-only normalization, kill switch: `disableAutoGain` defaults flag)

    /// Boost a quiet take toward full scale. The reference level is the 99.5th
    /// percentile of |sample|, not the absolute peak — every take starts with the
    /// hotkey's key-click transient, and one click must not block the boost for
    /// 10 s of quiet speech. The few samples above the percentile hard-clip to ±1
    /// (inaudible to whisper, and clicks carry no speech). Boost-only: audio that is
    /// already loud passes through untouched; gain is capped so near-silent takes
    /// don't have their noise floor amplified into fake speech.
    static func autoGain(_ samples: [Float], targetPeak: Float = 0.9, maxGain: Float = 10) -> (samples: [Float], gain: Float) {
        guard samples.count > 16 else { return (samples, 1) }
        // Extra silence must not shift the percentile (and every scaled
        // sample) between a pause and stop. Measure up to the last active
        // window, but apply gain to ALL audio before the real silence trim.
        // On very quiet mics use the entire take as before.
        let end = voicedEnd(samples)
        let count = end > 0 ? end : samples.count
        let reference = percentilePeak(samples, count: count)
        guard reference > 1e-5 else { return (samples, 1) }   // dead air — nothing to level
        let gain = min(maxGain, targetPeak / reference)
        guard gain > 1.1 else { return (samples, 1) }   // near level — a <10% boost isn't worth the copy
        var out = [Float](repeating: 0, count: samples.count)
        var g = gain
        vDSP_vsmul(samples, 1, &g, &out, 1, vDSP_Length(samples.count))
        var lo: Float = -1, hi: Float = 1
        vDSP_vclip(out, 1, &lo, &hi, &out, 1, vDSP_Length(out.count))
        return (out, gain)
    }

    /// Select the same order statistic as sorting all magnitudes, without
    /// allocating or sorting an array the length of the recording. Positive
    /// IEEE-754 floats have the same ordering as their unsigned bit patterns.
    static func percentilePeak(_ samples: [Float], count: Int) -> Float {
        var rank = Int(Float(count - 1) * 0.995)
        var prefix: UInt32 = 0, mask: UInt32 = 0
        for shift in stride(from: 24, through: 0, by: -8) {
            var bins = [Int](repeating: 0, count: 256)
            for i in 0..<count {
                let bits = abs(samples[i]).bitPattern
                if bits & mask == prefix { bins[Int((bits >> shift) & 255)] += 1 }
            }
            for (bucket, n) in bins.enumerated() {
                if rank < n { prefix |= UInt32(bucket) << shift; break }
                rank -= n
            }
            mask |= 255 << shift
        }
        return Float(bitPattern: prefix)
    }

    // MARK: Silence trim (RMS, 100 ms window, 0.01 threshold, 200 ms margin)

    private static let window = 1600
    private static let margin = 3200
    private static func voiced(_ samples: [Float], _ range: Range<Int>) -> Bool {
        samples.withUnsafeBufferPointer { buf in
            var rms: Float = 0
            vDSP_rmsqv(buf.baseAddress! + range.lowerBound, 1, &rms, vDSP_Length(range.count))
            return rms > 0.01
        }
    }

    static func voicedEnd(_ samples: [Float]) -> Int {
        // Anchor at zero. Include a final partial window: the last syllable
        // can arrive after a pause, just before stop.
        var end = samples.count
        while end > 0 {
            let previous = ((end - 1) / window) * window
            if voiced(samples, previous..<end) { break }
            end = previous
        }
        return end
    }

    static func trimSilence(_ samples: [Float]) -> [Float] {
        guard samples.count > window else { return samples }
        let end = voicedEnd(samples)
        guard end > 0 else { return samples }
        var start = 0
        while start < end && !voiced(samples, start..<min(start + window, end)) { start += window }
        start = max(0, start - margin)
        let stop = min(samples.count, end + margin)
        return start == 0 && stop == samples.count ? samples : Array(samples[start..<stop])
    }
}
