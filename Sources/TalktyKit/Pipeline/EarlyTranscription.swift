import Foundation

/// One scheduler per take. Polling can stop without cancelling a matching
/// in-flight decode. Nothing produced here goes to the UI or clipboard directly.
public actor EarlyTranscription {
    private let cloud: Bool
    private let decode: @Sendable ([Float]) async -> TranscriptionResult
    private var candidate: [Float]?
    private var attempt: Task<TranscriptionResult, Never>?
    private var paused = false
    private var stopped = false
    private var passes = 0
    private var threshold: Float = 0.01

    /// A short pause is useful once. Repeated mid-sentence breaks get a
    /// longer debounce. Within a pause, watch only the latest window for speech.
    var quietWindows: Int { paused ? 1 : (cloud ? 8 : 4 + 2 * passes) }

    init(cloud: Bool, decode: @escaping @Sendable ([Float]) async -> TranscriptionResult) {
        self.cloud = cloud
        self.decode = decode
    }

    public init(service: TranscriptionService, settings: AppSettings) {
        cloud = settings.model.isCloud
        decode = { samples in
            await service.transcribe(samples: samples, settings: settings, timeout: 5, early: true)
        }
    }

    public func monitor(_ audio: AudioCaptureService) async {
        while !Task.isCancelled && !stopped {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard !stopped, !Task.isCancelled else { return }
            guard let quiet = audio.quietTail(windows: quietWindows, threshold: threshold) else { return }
            await observe(quiet: quiet) {
                let preview = AudioCaptureService.pauseCandidate(audio.snapshot())
                threshold = preview.threshold
                return preview.samples
            }
            if passes >= (cloud ? 1 : 3) && attempt == nil { return }
        }
    }

    func observe(quiet: Bool, samples: () -> [Float]) async {
        guard !stopped, quiet != paused else { return }
        paused = quiet
        guard quiet else {
            // Speech resumed. Cancel immediately and allow the native decoder to
            // unwind before scheduling another pass.
            await discard()
            return
        }
        guard passes < (cloud ? 1 : 3) else { return }
        let audio = samples()
        guard audio.count >= 16_000, AudioCaptureService.voicedEnd(audio) > 0,
              !Task.isCancelled else { return }
        candidate = audio
        passes += 1
        attempt = Task.detached(priority: .userInitiated) { [decode] in
            guard !Task.isCancelled else { return .cancelled }
            return await decode(audio)
        }
    }

    private func discard() async {
        let old = attempt
        attempt = nil
        candidate = nil
        old?.cancel()
        _ = await old?.value
    }

    public func cancel() async {
        stopped = true
        await discard()
    }

    public func complete(final samples: [Float]) async -> TranscriptionResult? {
        stopped = true
        guard let attempt, candidate == samples, !Task.isCancelled else {
            await discard()
            return nil
        }
        var result = await withTaskCancellationHandler {
            await attempt.value
        } onCancel: { attempt.cancel() }
        guard !Task.isCancelled, !attempt.isCancelled, result.success,
              !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        result.reused = true
        Log.info("Reused whole recording from pause (pass \(passes))")
        return result
    }
}
