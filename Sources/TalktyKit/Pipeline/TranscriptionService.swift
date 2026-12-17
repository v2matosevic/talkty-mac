import Foundation

/// Orchestrates engine + post-processing into a final TranscriptionResult.
/// Owns the WhisperEngine and the currently-loaded model.
public final class TranscriptionService: @unchecked Sendable {   // engine is NSLock-guarded
    public let engine = WhisperEngine()
    private let cloud = CloudTranscriber()

    public init() {}

    public var isModelLoaded: Bool { engine.isLoaded }

    /// Load (or reload) a catalog model. Returns false if the model isn't ready.
    /// Cloud profiles have no local file/GPU/download: "ready" means an API key is
    /// present. The controller expires the local engine after a short grace period.
    @discardableResult
    public func loadModel(_ spec: ModelSpec, useGPU: Bool = true, warmup: Bool = true) -> Bool {
        if spec.isCloud {
            guard spec.id != "cloud-qwen3-asr" else { return false }
            let ready = KeychainService.hasOpenRouterKey
            Log.info("Cloud model selected: \(spec.id), \(ready ? "API key present" : "NO API key")")
            return ready
        }
        guard spec.isDownloaded else {
            Log.warning("Model not downloaded: \(spec.id)")
            return false
        }
        if engine.matches(path: spec.localURL.path, useGPU: useGPU) {
            Log.info("Reusing warm local model: \(spec.id)")
            return true
        }
        do {
            try engine.load(modelPath: spec.localURL.path, useGPU: useGPU)
            if warmup { engine.warmup() }
            return true
        } catch {
            Log.error("Model load failed: \(error)")
            return false
        }
    }

    public func unload() {
        engine.unload()
    }

    /// The language whisper will actually decode with for these settings.
    public static func effectiveLanguage(_ settings: AppSettings) -> String {
        let model = settings.model
        return Languages.resolve(
            requested: settings.autoDetectLanguage && model.supportsAutoDetect ? "auto" : settings.language,
            model: model)
    }

    /// Transcribe 16 kHz mono samples into a finished result (post-processed).
    public func transcribe(samples: [Float], settings: AppSettings,
                           cancellation: WhisperEngine.Cancellation = .init()) -> TranscriptionResult {
        guard engine.isLoaded else { return .failure("Model not loaded") }
        guard !samples.isEmpty else { return TranscriptionResult(text: "", duration: 0) }

        let language = Self.effectiveLanguage(settings)
        let prompt = buildPrompt(settings, language: language)
        let replacements = Self.replacements(settings)

        let audioCtx = Self.experimentalAudioCtx(sampleCount: samples.count)
        let beamSize: Int32 = settings.enhancedDecoding ? 5 : Self.beamSize
        let t0 = Date()
        do {
            let segments = try engine.transcribeSegments(samples: samples, language: language,
                                                         initialPrompt: prompt, audioCtx: audioCtx,
                                                         beamSize: beamSize, cancellation: cancellation)
            let text = TextPostProcessor.process(segments: segments, replacements: replacements)
            let dur = -t0.timeIntervalSinceNow
            let rtf = dur / max(Double(samples.count) / Constants.sampleRate, 0.001)
            Log.info("Transcribed \(samples.count) samples in \(String(format: "%.2f", dur))s (RTF \(String(format: "%.2f", rtf)))"
                + (beamSize > 1 ? " beam=\(beamSize)" : ""))
            var result = TranscriptionResult(text: text, duration: dur)
            result.original = segments.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            return result
        } catch WhisperEngine.EngineError.cancelled {
            return .cancelled
        } catch {
            Log.error("Transcription failed: \(error)")
            return .failure("\(error)")
        }
    }

    /// Async wrapper with a hard timeout. On timeout the engine's abort_callback is
    /// tripped, so whisper bails at its next decode step and releases the engine lock
    /// (instead of pinning CPU/the lock until the runaway run finished on its own).
    public func transcribe(samples: [Float], settings: AppSettings,
                           timeout: TimeInterval = Constants.transcriptionTimeout, early: Bool = false) async -> TranscriptionResult {
        if settings.model.isCloud && !early {
            return await transcribeCloud(samples: samples, settings: settings, retry: true)
        }
        let signal = WhisperEngine.Cancellation()
        return await withTaskGroup(of: TranscriptionResult.self) { group in
            group.addTask { [self] in
                guard !Task.isCancelled else { return .cancelled }
                if settings.model.isCloud {
                    return await transcribeCloud(samples: samples, settings: settings, retry: false)
                }
                return await withTaskCancellationHandler {
                    transcribe(samples: samples, settings: settings, cancellation: signal)
                } onCancel: { signal.cancel() }
            }
            group.addTask {
                do { try await Task.sleep(for: .seconds(timeout)) } catch { return .cancelled }
                return .failure("Transcription timed out after \(Int(timeout))s")
            }
            let first = await group.next()
            group.cancelAll()
            return first ?? .failure("Transcription produced no result")
        }
    }

    /// Cloud transcription via OpenRouter, then the SAME deterministic post-processing
    /// the local path uses (vocabulary replacements, hallucination strip, punctuation).
    /// The API key is read from the Keychain at point of use.
    private func transcribeCloud(samples: [Float], settings: AppSettings, retry: Bool) async -> TranscriptionResult {
        let model = settings.model
        guard let slug = model.openRouterModelId else { return .failure("No cloud model selected.") }
        guard let key = KeychainService.openRouterKey else {
            return .failure("OpenRouter API key not set. Add it in Settings.")
        }
        let language = Self.effectiveLanguage(settings)
        let terms = settings.sendCloudHints ? Self.hints(settings, limit: slug.hasPrefix("microsoft/") ? 4800 : 200) : []
        var result = await cloud.transcribe(samples: samples, modelId: slug, language: language, apiKey: key,
                                            retry: retry, terms: terms)
        guard result.success else { return result }

        let cleaned = TextPostProcessor.process(segments: [result.text], replacements: Self.replacements(settings))
        let retried = result.retried
        let original = result.text
        result = TranscriptionResult(text: cleaned, duration: result.duration)
        result.original = original
        result.retried = retried
        return result
    }

    private static func replacements(_ settings: AppSettings) -> [String: String] {
        settings.useCustomVocabulary ? (settings.textReplacements ?? DefaultVocabulary.defaultReplacements) : [:]
    }

    /// [EXPERIMENTAL] Size the encoder's attention window to the clip instead of the
    /// full 30 s: the single biggest encoder-latency lever for short dictations, but
    /// whisper documents the knob as quality-affecting if undersized. Off by default;
    /// A/B on real takes with (takes effect immediately, no relaunch):
    ///   defaults write hr.version2.talkty experimentalAudioCtx -bool YES
    /// Compare the logged "audio_ctx=…" RTF lines against baseline takes.
    private static func experimentalAudioCtx(sampleCount: Int) -> Int32 {
        guard UserDefaults.standard.bool(forKey: "experimentalAudioCtx") else { return 0 }
        let seconds = Double(sampleCount) / Constants.sampleRate
        // 1500 positions = 30 s → 50/s; +2 s headroom, floor 256, never above default.
        let ctx = Int32(min(1500, max(256, Int(((seconds + 2) / 30.0 * 1500).rounded(.up)))))
        Log.info("audio_ctx=\(ctx) (experimental, clip \(String(format: "%.1f", seconds))s)")
        return ctx
    }

    /// [A/B] Beam search (5 beams) instead of greedy decoding. Read per take, no relaunch:
    ///   defaults write hr.version2.talkty beamSearch -bool YES
    /// Look for "beam=5" on the Transcribed log line.
    static var beamSize: Int32 {
        UserDefaults.standard.bool(forKey: "beamSearch") ? 5 : 1
    }

    /// Talkty 2 bounds English hints at 200 characters. Keep the existing
    /// English-only gate and Whisper's token ceiling for multibyte names.
    public func buildPrompt(_ settings: AppSettings, language: String? = nil) -> String? {
        guard settings.useCustomVocabulary, (language ?? Self.effectiveLanguage(settings)) == "en" else { return nil }
        var terms = Self.hints(settings, limit: 200)
        while !terms.isEmpty {
            let prompt = terms.joined(separator: ", ")
            if engine.tokenCount(prompt) <= WhisperEngine.maxPromptTokens { return prompt }
            terms.removeLast()
        }
        return nil
    }

    static func hints(_ settings: AppSettings, limit: Int) -> [String] {
        guard settings.useCustomVocabulary else { return [] }
        var used = 0
        return prioritizedTerms(settings.customVocabulary ?? DefaultVocabulary.codingTerms,
                                priority: Set(settings.priorityHints)).prefix(50).filter {
            let count = $0.count
            let cost = count + (used == 0 ? 0 : 2)
            guard count <= 96, used + cost <= limit else { return false }
            used += cost
            return true
        }
    }

    static func prioritizedTerms(_ terms: [String], priority: Set<String> = []) -> [String] {
        let defaults = Spelling.builtIns
        var seen = Set<String>(), personal = [String](), starter = [String]()
        for term in terms {
            let word = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !word.isEmpty, seen.insert(word.lowercased()).inserted else { continue }
            if defaults.contains(word.lowercased()) && !priority.contains(word) { starter.append(word) } else { personal.append(word) }
        }
        return personal + starter
    }

    public static func assemblePrompt(terms: [String]) -> String {
        if terms.isEmpty { return DefaultVocabulary.promptContext }
        return DefaultVocabulary.promptContext + " Terminology: " + terms.joined(separator: ", ") + "."
    }
}
