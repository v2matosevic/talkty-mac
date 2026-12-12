import Foundation
import CryptoKit
import AVFoundation
@testable import TalktyKit

@MainActor
func parityTests() async throws {
    let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"modelId":"base.en","autoPaste":true}"#.utf8))
    check(!old.enhancedDecoding && !old.voiceCommands && !old.earlyCloudTranscription && old.autoPaste,
          "upgrade preserves output and keeps new features opt-in")
    var enabled = old
    enabled.enhancedDecoding = true
    enabled.voiceCommands = true
    enabled.earlyCloudTranscription = true
    eq(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(enabled)), enabled, "settings round trip")
    let terms = TranscriptionService.prioritizedTerms(DefaultVocabulary.codingTerms + ["MyProject", "myproject"])
    eq(terms.first, "MyProject", "a new name outranks the defaults")
    eq(terms.filter { $0.lowercased() == "myproject" }.count, 1, "duplicate terms don't waste tokens")

    let voice = [Float](repeating: 0.9, count: 16_000)
    let pause = voice + [Float](repeating: 0, count: 12_800)
    check(AudioCaptureService.hasQuietTail(pause, sampleRate: 16_000, windows: 8), "800 ms quiet tail")
    check(!AudioCaptureService.hasQuietTail(voice, sampleRate: 16_000, windows: 4), "active speech isn't a pause")
    let resumed = pause + [Float](repeating: 0.5, count: 300)
    check(!AudioCaptureService.hasQuietTail(resumed, sampleRate: 16_000, windows: 4), "late speech ends pause")
    eq(AudioCaptureService.trimSilence(resumed).count, resumed.count, "keep final partial word after silence")
    let ramp = (0..<48_000).map { Float($0 % 960) / 3000 }
    func finalized(_ zeros: Int) -> [Float] {
        AudioCaptureService.finalize(RawTake(samples: ramp + [Float](repeating: 0, count: zeros), sampleRate: 48_000))
    }
    check(finalized(24_000) == finalized(48_000), "extra silence at hardware rate preserves gain and trimmed samples")
    let candidate = AudioCaptureService.trimSilence(pause)
    let final = AudioCaptureService.trimSilence(pause + [Float](repeating: 0, count: 1600))
    let scheduler = EarlyTranscription(cloud: false) { _ in TranscriptionResult(text: "Full take", duration: 1) }
    await scheduler.observe(quiet: true) { candidate }
    await scheduler.observe(quiet: true) { fatalError("Repeat snapshot in same pause") }
    eq(await scheduler.complete(final: final)?.text, "Full take", "matching full audio can reuse")
    let changed = EarlyTranscription(cloud: false) { _ in TranscriptionResult(text: "Stale", duration: 1) }
    await changed.observe(quiet: true) { candidate }
    var different = final
    different[33] -= 0.001
    check(await changed.complete(final: different) == nil, "even a one-sample change rejects provisional output")
    for result in [TranscriptionResult.failure("error"), .cancelled, .init(text: "   ", duration: 1)] {
        let attempt = EarlyTranscription(cloud: false) { _ in result }
        await attempt.observe(quiet: true) { candidate }
        check(await attempt.complete(final: final) == nil, "failed, empty or cancelled results need a final pass")
    }
    for cloud in [false, true] {
        let worker = EarlyTranscription(cloud: cloud) { _ in
            try? await Task.sleep(for: .seconds(5))
            return .init(text: "obsolete", duration: 1)
        }
        let limit = cloud ? 1 : 3
        for _ in 0..<limit {
            await worker.observe(quiet: true) { candidate }
            await worker.observe(quiet: false) { fatalError("Resuming should cancel without a snapshot") }
        }
        await worker.observe(quiet: true) { fatalError("Unbounded early calls") }
        check(await worker.complete(final: candidate) == nil, "resuming cancels work within pass budget")
    }

    try await testCompanions()
    if let fixture = ProcessInfo.processInfo.environment["TALKTY_ADE_FIXTURE"] {
        try await checkRustReceiver(root: URL(fileURLWithPath: fixture))
    }
    if ProcessInfo.processInfo.environment["TALKTY_CHECK_WHISPER"] == "1" {
        try await checkWhisper()
    }
    if ProcessInfo.processInfo.environment["TALKTY_CHECK_ADE"] == "1" {
        _ = try await DraftOutbox.shared.destinations()
        check(true, "read-only local ADE handshake and inventory")
        print("Read-only ADE discovery succeeded")
    }
}

// Deterministic isolated protocol fixture. No sockets, registry, real Keychain,
// clipboard, voice actions or agent drafts.
private final class Fixture: URLProtocol {
    static var reply: (URLRequest) throws -> (Int, Data) = { _ in throw URLError(.unsupportedURL) }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (code, body) = try Self.reply(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

@MainActor
private func testCompanions() async throws {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: temp) }
    let folder = temp.appendingPathComponent("outbox")
    let key = SymmetricKey(size: .bits256)
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [Fixture.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel(); Fixture.reply = { _ in throw URLError(.unsupportedURL) } }
    func open() -> DraftOutbox { DraftOutbox(folder: folder, directory: temp, session: session, key: { key }) }
    let destination = DraftDestination(workspaceId: "ws", workspaceName: "Project", targetId: "target",
                                       targetName: "Agent", sessionId: "first", window: "main", conversationKey: "chat")
    let draft = DraftSubmission(destination: destination, text: String(repeating: "Entire instruction.\n", count: 200))
    let outbox = open()
    check(try await !outbox.stage(draft), "no receiver leaves a pending copy")
    let file = folder.appendingPathComponent(draft.id + ".capture")
    let bytes = try Data(contentsOf: file)
    check(bytes.range(of: Data("Entire instruction".utf8)) == nil, "pending file doesn't expose speech")
    let reopened = open()
    let saved = try await reopened.pending().items.first
    eq(saved?.id, draft.id, "restart retains operation")
    eq(saved?.text, draft.text, "restart retains whole text")
    eq(saved?.destination, destination, "restart retains exact session and conversation")
    let inaccessible = DraftOutbox(folder: folder, key: { SymmetricKey(size: .bits256) })
    eq(try await inaccessible.pending().unreadable, 1, "wrong key cannot open or delete a draft")

    let token = String(repeating: "f", count: 48)
    let instance = UUID().uuidString
    let base = "http://127.0.0.1:48999"
    func record(_ service: String, url: String) throws {
        let json: [String: Any] = ["pid": getpid(), "service": service, "recordVersion": 1,
                                  "instanceId": instance, "token": token, "url": url]
        try JSONSerialization.data(withJSONObject: json).write(to: temp.appendingPathComponent(service + ".json"))
    }

    var calls: [String] = []
    var mismatch = true
    var voiceID = ""
    var badHealth = true
    let capture = "hephaestus-capture"
    let voice = "hermes-voice"
    var service = capture
    Fixture.reply = { request in
        let path = request.url!.path
        calls.append(path)
        let json: [String: Any]
        if path == "/health" {
            guard request.value(forHTTPHeaderField: "x-capture-token") == nil,
                  request.value(forHTTPHeaderField: "x-voice-token") == nil else { throw URLError(.badURL) }
            json = ["service": service, "pid": getpid(), "protocolVersion": 1,
                    "instanceId": badHealth ? UUID().uuidString : instance, "features": ["idempotent-commands"]]
        } else {
            guard request.value(forHTTPHeaderField: service == capture ? "x-capture-token" : "x-voice-token") == token
            else { return (401, Data()) }
            if request.httpMethod == "POST" {
                var body = request.httpBody ?? Data()
                if let stream = request.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    var buffer = [UInt8](repeating: 0, count: 512)
                    while true {
                        let n = stream.read(&buffer, maxLength: buffer.count)
                        if n <= 0 { break }
                        body.append(contentsOf: buffer.prefix(n))
                    }
                }
                if path == "/command" {
                    let command = try JSONSerialization.jsonObject(with: body) as! [String: Any]
                    voiceID = command["operationId"] as! String
                } else {
                    let payload = try JSONDecoder().decode(DraftSubmission.self, from: body)
                    guard payload.id == draft.id, payload.destination == destination, payload.text == draft.text,
                          payload.captureId == draft.captureId else { throw URLError(.badURL) }
                    throw URLError(.timedOut)
                }
                return (503, Data())
            }
            if service == capture {
                var target = try JSONSerialization.jsonObject(with: JSONEncoder().encode(destination)) as! [String: Any]
                if mismatch { target["sessionId"] = "replacement" }
                json = ["operationId": draft.id, "destination": target, "state": "staged"]
            } else {
                json = ["operationId": mismatch ? "wrong" : voiceID, "deliveryState": "completed",
                        "ok": true, "outcome": "executed"]
            }
        }
        return (200, try JSONSerialization.data(withJSONObject: json))
    }
    try record(capture, url: "https://example.org")
    check(try await !reopened.retry(id: draft.id) && calls.isEmpty, "no non-loopback requests")
    try record(capture, url: base)
    check(try await !reopened.retry(id: draft.id) && calls == ["/health"], "wrong instance receives no speech")
    badHealth = false
    calls = []
    check(try await !reopened.retry(id: draft.id), "replacement session cannot accept receipt")
    eq(calls, ["/health", "/drafts", "/operations/" + draft.id], "lost response uses GET only")
    mismatch = false
    check(try await reopened.retry(id: draft.id), "matching receipt settles saved delivery")
    check(try await reopened.pending().items.isEmpty, "accepted draft removed from outbox")
    service = voice
    try record(voice, url: base)
    let endpoint = try await CompanionEndpoint.connect(.voice, directory: temp, session: session)
    calls = []
    let reply = try await endpoint.command(text: "fixture", foregroundApp: nil)
    check(reply.ok && !voiceID.isEmpty, "matched voice receipt")
    eq(calls, ["/command", "/operations/" + voiceID], "server failure never repeats an action")
    mismatch = true
    do {
        _ = try await endpoint.command(text: "fixture", foregroundApp: nil)
        check(false, "wrong voice receipt cannot succeed")
    } catch { check(true, "wrong voice receipt remains uncertain") }
}

// Optional checks using the ADE repository's isolated capture_fixture and
// whisper.cpp's public JFK WAV. They never use a real microphone or draft.
@MainActor
private func checkRustReceiver(root: URL) async throws {
    let marker = try String(contentsOf: root.appendingPathComponent("fixture-only"), encoding: .utf8)
    guard marker == "isolated capture qualification" else { throw URLError(.badURL) }
    let directory = root.appendingPathComponent("services")
    let endpoint = try await CompanionEndpoint.connect(.drafts, directory: directory)
    let choices = try await endpoint.destinations()
    guard choices.count == 1, let destination = choices.first,
          destination.sessionId == "fixture-session", destination.targetId == "fixture-agent"
    else { throw URLError(.badServerResponse) }
    let text = String(repeating: "Keep both lines.\nČuvaj sve riječi.\n", count: 100)
    let draft = DraftSubmission(destination: destination, text: text)
    let outbox = DraftOutbox(folder: root.appendingPathComponent("test-outbox"),
                             directory: directory, key: { SymmetricKey(size: .bits256) })
    check(try await outbox.stage(draft), "real ADE accepts complete draft")
    check(try await endpoint.stage(draft), "real ADE accepts a replay without duplication")
    let inbox = root.appendingPathComponent("inbox")
    let entries = try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)
    eq(entries.count, 1, "one stored operation after replay")
    let file = inbox.appendingPathComponent(draft.id).appendingPathComponent("draft.json")
    let stored = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
    eq(stored?["text"] as? String, text, "actual ADE preserves complete UTF-8 text")
    eq(stored?["state"] as? String, "staged", "nothing automatically submitted")
    check(try await outbox.pending().items.isEmpty, "matching native receipt clears pending copy")
    print("Completed isolated draft test with native ADE")
}

@MainActor
private func checkWhisper() async throws {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: "Vendor/whisper.cpp/samples/jfk.wav"))
    let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: pcm)
    let audio = Array(UnsafeBufferPointer(start: pcm.floatChannelData![0], count: Int(pcm.frameLength)))
    var settings = AppSettings()
    settings.modelId = "large-v3-turbo"
    settings.useCustomVocabulary = false
    let service = TranscriptionService()
    defer { service.unload() }
    guard service.loadModel(settings.model) else { throw WhisperEngine.EngineError.notLoaded }
    let start = audio + [Float](repeating: 0, count: 8_000)
    let first = AudioCaptureService.finalize(RawTake(samples: start, sampleRate: 16_000))
    let final = AudioCaptureService.finalize(RawTake(samples: start + [Float](repeating: 0, count: 8_000),
                                                     sampleRate: 16_000))
    let baseline = await service.transcribe(samples: final, settings: settings)
    check(baseline.text.lowercased().contains("country"), "public sample decoded")
    let stale = EarlyTranscription(service: service, settings: settings)
    await stale.observe(quiet: true) { first }
    try await Task.sleep(for: .milliseconds(50))
    await stale.observe(quiet: false) { [] }
    let recovered = await service.transcribe(samples: final, settings: settings)
    eq(recovered.text, baseline.text, "decoder recovers after early cancellation")
    let early = EarlyTranscription(service: service, settings: settings)
    check(first == final, "public WAV keeps identical samples when silence grows")
    await early.observe(quiet: true) { first }
    try await Task.sleep(for: .seconds(3))
    let timer = ContinuousClock.now
    let result = await early.complete(final: final)
    print("Final decode: \(baseline.duration)s. Exact-match lookup: \(timer.duration(to: .now)). Additional silence kept identical samples: \(first == final)")
    eq(result?.text, baseline.text, "exact match produces baseline text")
}
