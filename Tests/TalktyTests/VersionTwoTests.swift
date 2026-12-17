import Foundation
import CryptoKit
import AVFoundation
@testable import TalktyKit

@MainActor
func versionTwoTests() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }

    let ownershipURL = directory.appendingPathComponent("profile.lock")
    var owner = try InstanceLock(at: ownershipURL)
    check(owner != nil, "first Talkty can acquire a profile")
    check(try InstanceLock(at: ownershipURL) == nil, "duplicate Talkty cannot write the active profile")
    owner = nil
    check(try InstanceLock(at: ownershipURL) != nil, "quitting lets Talkty reopen without deleting a lock file")

    func skip(pid: pid_t? = 80, current: pid_t? = 80, own: pid_t = 3,
              window: UInt32? = 2, next: UInt32? = 2, clipboard: Bool = true,
              ready: Bool = true) -> AutoPasteService.SkipReason? {
        AutoPasteService.skipReason(modifiersReleased: ready, clipboardUnchanged: clipboard,
            pid: pid, currentPID: current, ownPID: own, window: window, currentWindow: next)
    }
    check(skip() == nil, "unchanged paste target")
    eq(skip(pid: nil), .noTarget, "missing paste destination")
    eq(skip(own: 80), .ownWindow, "recording from dashboard stays out of Talkty")
    eq(skip(current: 81), .app, "changed foreground process")
    eq(skip(next: 42), .window, "same app but another window")
    eq(skip(clipboard: false), .clipboard, "preserve a newer copy")
    eq(skip(ready: false), .modifiers, "never paste with the hotkey held")

    // A soft syllable below the raw threshold can be clearly audible after
    // gain. It should not reserve the decoder for an unusable partial take.
    let voice = [Float](repeating: 0.2, count: 24_000)
    let soft = voice + [Float](repeating: 0.006, count: 6_400)
    check(AudioCaptureService.hasQuietTail(soft, sampleRate: 16_000, windows: 4), "raw levels look paused")
    let provisional = AudioCaptureService.pauseCandidate(RawTake(samples: soft, sampleRate: 16_000))
    check(provisional.samples.isEmpty, "no early decode on boosted speech")
    check(!AudioCaptureService.hasQuietTail(soft, sampleRate: 16_000, windows: 4, threshold: provisional.threshold),
          "adjusted level recognizes soft speech")
    let pause = soft + [Float](repeating: 0, count: 8_000)
    let stable = AudioCaptureService.pauseCandidate(RawTake(samples: pause, sampleRate: 16_000))
    let final = AudioCaptureService.finalize(RawTake(samples: pause + [Float](repeating: 0, count: 8_000), sampleRate: 16_000))
    check(stable.samples == final && stable.samples.count > soft.count, "stable preview includes the last quiet syllable")
    let worker = EarlyTranscription(cloud: false) { _ in .cancelled }
    eq(await worker.quietWindows, 4, "first local pause starts at 400 ms")
    await worker.observe(quiet: true) { stable.samples }
    eq(await worker.quietWindows, 1, "monitor speech without extending the active pause")
    await worker.observe(quiet: false) { [] }
    eq(await worker.quietWindows, 6, "back off after an interrupted pass")
    let cloudWorker = EarlyTranscription(cloud: true) { _ in .cancelled }
    eq(await cloudWorker.quietWindows, 8, "cloud pause still requires 800 ms")

    let legacy = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"modelId":"large-v3-turbo","language":"hr"}"#.utf8))
    check(legacy.fasterFinish && legacy.learnSpelling && !legacy.sendCloudHints && !legacy.pasteLastShortcut,
          "1.x profiles retain local optimization and opt out of new uploads and shortcuts")
    eq(legacy.language, "hr", "existing language stays selected")
    var current = legacy
    current.fasterFinish = false
    current.learnSpelling = false
    current.suppressedSpellings = ["AcmeCloud"]
    current.sendCloudHints = true
    current.pasteLastShortcut = true
    current.customVocabulary = []
    current.textReplacements = [:]
    var back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(current))
    back.fillDefaultsIfNeeded()
    eq(back, current, "v2 preferences including empty vocabulary round-trip")
    let compact = AppSettings().model
    eq(compact.displayName, "Turbo Q5", "new installs default to compact multilingual Turbo")
    check(ModelCatalog.all.filter { !$0.isCloud }.allSatisfy { $0.digest?.count == 64 }, "all local model downloads pinned")
    eq(Set(ModelCatalog.localModels.map(\.id)), Set(ModelCatalog.all.filter { !$0.isCloud }.map(\.id)), "all local models selectable")
    eq(Set(ModelCatalog.all.map(\.id)).count, ModelCatalog.all.count, "distinct model IDs")
    let fixture = directory.appendingPathComponent("test.part")
    try Data("abc".utf8).write(to: fixture)
    check(try ModelDownloadService.verify(fixture, digest: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
          "streaming digest accepts complete data")
    check(try !ModelDownloadService.verify(fixture, digest: compact.digest!), "wrong digest rejected")

    let h = directory.appendingPathComponent("history.json")
    let key = SymmetricKey(size: .bits256)
    let seed = HistoryEntry(text: "Keep me", durationSeconds: 1)
    try JSONEncoder().encode([seed]).write(to: h)
    let store = HistoryStore(url: h, key: { _ in key })
    eq(store.entries, [seed], "read previous JSON history")
    store.toggleStar(id: seed.id)
    for i in 1...52 {
        var entry = HistoryEntry(text: "Saved result \(i)", durationSeconds: 0.1)
        entry.original = "AcmeCloud \(i)"
        entry.modelName = "Turbo Q5"
        entry.stopToText = 0.2
        store.add(entry)
    }
    store.flush()
    let sealed = try Data(contentsOf: h)
    check(sealed.range(of: Data("AcmeCloud".utf8)) == nil, "no plaintext in stored history")
    let reopened = HistoryStore(url: h, key: { _ in key })
    eq(reopened.entries.count, 51, "50 ordinary results plus starred items")
    check(reopened.entries.last?.isStarred == true, "star selection survives reload")
    eq(reopened.entries.first?.original, "AcmeCloud 52", "original wording survives reload")
    eq(reopened.learned, ["AcmeCloud"], "learn only from retained original words")
    let locked = HistoryStore(url: h, key: { _ in SymmetricKey(size: .bits256) })
    locked.add(seed)
    locked.flush()
    check(locked.persistenceError, "locked history surfaces warning")
    eq(try Data(contentsOf: h), sealed, "unreadable history is never overwritten")
    let separate = directory.appendingPathComponent("stars")
    let starred = HistoryStore(url: separate, key: { _ in key })
    starred.add(seed)
    starred.toggleStar(id: seed.id)
    starred.add(HistoryEntry(text: "remove", durationSeconds: 1))
    starred.clearUnstarred()
    starred.flush()
    eq(HistoryStore(url: separate, key: { _ in key }).entries.map(\.id), [seed.id], "clear keeps starred items on disk")
    reopened.toggleStar(id: seed.id)
    eq(reopened.entries.count, 50, "unstarring restores ordinary retention limit")
    reopened.clear()
    reopened.flush()
    check(HistoryStore(url: h, key: { _ in key }).entries.isEmpty, "clear removes stored results")
    check(reopened.learned.isEmpty, "clear also removes learned names")

    func take(_ text: String) -> HistoryEntry { HistoryEntry(text: text, durationSeconds: 1) }
    check(Spelling.learn([take("AcmeCloud AcmeCloud")]).isEmpty, "one vote per take")
    check(Spelling.learn([take("AcmeCloud"), take("AcmeCloud"), take("ACmeCloud")]).isEmpty, "ignore ambiguous variants")
    let examples = [take("git checkout OtherBranch"), take("use /OtherBranch/ here"), take("AcmeCloud")]
    eq(Spelling.learn(examples + examples), ["AcmeCloud"], "ignore command arguments and paths")
    var dictionary = AppSettings()
    dictionary.textReplacements = ["abc": "def", "def": "xyz", "abc xyz": "longer", "mac os": "macOS"]
    dictionary.customVocabulary = ["PostgreSQL", "Čakovec"]
    let derived = Spelling.applying(["AcmeCloud"], to: dictionary)
    eq(TextPostProcessor.applyReplacements("abc xyz abc def Mac OS acmecloud postgresql", derived.textReplacements!),
       "longer def xyz macOS AcmeCloud PostgreSQL", "longest whole word, single pass, distinctive capitalization")
    eq(TextPostProcessor.applyReplacements("abc https://example.com/abc abc.swift --abc", ["abc": "fixed"]),
       "fixed https://example.com/abc abc.swift --abc", "never replace inside code, files or links")
    eq(TextPostProcessor.process(segments: ["git  checkout abc"], replacements: ["abc": "fixed"]),
       "git  checkout abc", "preserve command including spaces")
    eq(TextPostProcessor.process(segments: ["Write the words thanks for watching."]),
       "Write the words thanks for watching.", "intentional closing sentence retained")
    dictionary.suppressedSpellings = ["AcmeCloud"]
    check(Spelling.applying(["AcmeCloud"], to: dictionary).textReplacements?["AcmeCloud"] == nil, "suppression works")
    var promoted = AppSettings()
    promoted.priorityHints = ["macOS"]
    eq(TranscriptionService.hints(promoted, limit: 200).first, "macOS", "promoted starter reaches compact hint budget")
    let hints = TranscriptionService.hints(derived, limit: 200)
    check(!hints.contains("AcmeCloud") && hints.first == "Čakovec", "personal hints first, learned names never sent")
    for model in ["microsoft/mai-transcribe-2", "microsoft/mai-transcribe-2.5", "openai/gpt-4o-transcribe", "elevenlabs/scribe-v2"] {
        let request = CloudTranscriber().buildRequest(samples: [0.1], modelId: model, language: "auto", apiKey: "test", terms: hints)!
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        check(body["language"] == nil, "auto omits language for \(model)")
        if model.hasSuffix("2.5") { eq(body["keyterms"] as? [String], hints, "MAI 2.5 keyterms") }
        else if model.hasPrefix("microsoft") { check(body["provider"] != nil, "MAI 2 Azure options") }
        else if model.hasPrefix("openai") { eq(body["prompt"] as? String, hints.joined(separator: ", "), "OpenAI prompt") }
        else { check(body["keyterms"] == nil && body["prompt"] == nil, "avoid unexpected Scribe surcharge") }
    }

    let audio = (0..<48000).map { Float(sin(Double($0))) }
    for count in [17, 137, 1600, 15999, 48000] {
        let expected = audio.prefix(count).map { abs($0) }.sorted()[Int(Float(count - 1) * 0.995)]
        eq(AudioCaptureService.percentilePeak(audio, count: count), expected, "linear gain equals full sort for \(count)")
    }
    let file = directory.appendingPathComponent("retry.dat")
    let retries = RecoveryStore(url: file, key: { _ in key })
    let local = RetryTake(samples: audio, modelID: compact.id)
    let cloud = RetryTake(samples: audio, modelID: "cloud-mai-2")
    check(!local.permits(ModelCatalog.spec(for: cloud.modelID)), "offline retry cannot upload")
    check(!cloud.permits(ModelCatalog.spec(for: "cloud-mai-2.5")), "no provider change on paid retry")
    check(cloud.permits(compact), "cloud retry can move offline")
    try await retries.save(local)
    check(!FileManager.default.fileExists(atPath: file.path), "no local audio file")
    try await retries.save(cloud)
    try await retries.discard(id: local.id)
    let restored = try await retries.load()
    check(restored?.samples == audio && restored?.id == cloud.id, "encrypted cloud retry survives unrelated discard")
    try await retries.discard(id: cloud.id)
    check(try await retries.load() == nil, "encrypted cloud retry discarded")

    final class Mixer: @unchecked Sendable {
        var level: Float = 0.7
        var output: UInt32 = 8
        var writes: [UInt32] = []
    }
    let mixer = Mixer()
    let volume = VolumeDuckingService(device: { mixer.output }, read: { _ in mixer.level },
        write: { id, level in mixer.level = level; mixer.writes.append(id); return true })
    volume.duck(to: 0.3)
    volume.restoreImmediately()
    check(mixer.writes == [8, 8] && mixer.level == 0.7, "duck restores original volume on quit")
    var first: Float?
    let manual = VolumeDuckingService(device: { 8 }, read: { _ in mixer.level },
        write: { _, level in first = level; mixer.level = 0.5; return true })
    manual.duck(to: 0.3)
    manual.restoreImmediately()
    check(abs((first ?? 0) - 0.21) < 0.0001 && mixer.level == 0.5, "relative duck, manual changes win")

    if let path = ProcessInfo.processInfo.environment["TALKTY_CHECK_Q5"] {
        let service = TranscriptionService()
        defer { service.unload() }
        try service.engine.load(modelPath: path)
        check(service.engine.matches(path: path, useGPU: true), "warm model identity matches")
        check(!service.engine.matches(path: path, useGPU: false), "different acceleration needs reload")
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: "Vendor/whisper.cpp/samples/jfk.wav"))
        let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: pcm)
        let samples = Array(UnsafeBufferPointer(start: pcm.floatChannelData![0], count: Int(pcm.frameLength)))
        var settings = AppSettings()
        settings.autoDetectLanguage = true
        let auto = await service.transcribe(samples: samples, settings: settings)
        check(auto.text.lowercased().contains("country"), "auto-detect transcribes after identification")
        settings.autoDetectLanguage = false
        let early = EarlyTranscription(service: service, settings: settings)
        await early.observe(quiet: true) { samples }
        try await Task.sleep(for: .seconds(3))
        let start = ContinuousClock.now
        let result = await early.complete(final: samples)
        print("Turbo Q5 exact-match lookup \(start.duration(to: .now))")
        check(result?.reused == true && result?.text.lowercased().contains("country") == true, "real Q5 early reuse")
    }
}
