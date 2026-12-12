import Foundation

public struct DraftDestination: Codable, Hashable, Sendable {
    public let workspaceId, workspaceName, targetId, targetName, sessionId, window: String
    public let conversationKey: String?
    public var label: String { "\(workspaceName) / \(targetName)" }
}

public struct DraftSubmission: Codable, Identifiable, Sendable {
    public var id: String { operationId }
    public let operationId, captureId, revision, source, text: String
    public let destination: DraftDestination

    public init(destination: DraftDestination, text: String) {
        self.destination = destination
        self.text = text
        operationId = UUID().uuidString.lowercased()
        captureId = UUID().uuidString.lowercased()
        revision = "1"
        source = "talkty"
    }
}

public struct CommandReply: Decodable, Sendable {
    let operationId, deliveryState: String
    public let ok: Bool
    public let detail: String?
    public let outcome: String
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Both companion protocols advertise temporary loopback ports. A registry entry
/// alone is insufficient: verify the live instance before sharing text or tokens.
struct CompanionEndpoint: Sendable {
    enum Service: String { case drafts = "hephaestus-capture", voice = "hermes-voice" }
    struct Record: Decodable {
        let service, url, token: String
        let recordVersion: Int
        let pid: Int32
        let instanceId: String?
    }
    struct Health: Decodable {
        let service: String
        let pid: Int32
        let instanceId: String?
        let protocolVersion: Int?
        let features: [String]?
    }
    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Version2/services")
    static let client: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    let service: Service
    let base: URL
    let token: String
    let session: URLSession

    static func connect(_ service: Service, directory: URL = directory,
                        session: URLSession = client) async throws -> Self {
        let file = directory.appendingPathComponent(service.rawValue + ".json")
        let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
        guard record.recordVersion == 1, record.service == service.rawValue,
              record.pid > 0, kill(record.pid, 0) == 0,
              record.token.count >= 32, !record.token.contains(where: { $0.isWhitespace }),
              let base = URL(string: record.url), let port = base.port, (1...65535).contains(port),
              record.url == "http://127.0.0.1:\(port)" else { throw URLError(.badURL) }
        let endpoint = Self(service: service, base: base, token: record.token, session: session)
        let health: Health = try await endpoint.request("health")
        guard health.service == record.service, health.pid == record.pid else { throw URLError(.badServerResponse) }
        switch service {
        case .drafts:
            guard let instance = record.instanceId, UUID(uuidString: instance) != nil,
                  health.instanceId == instance, health.protocolVersion == 1 else { throw URLError(.badServerResponse) }
        case .voice:
            guard health.features?.contains("idempotent-commands") == true else { throw URLError(.badServerResponse) }
        }
        return endpoint
    }

    private func request<R: Decodable>(_ path: String, body: Data? = nil) async throws -> R {
        try Task.checkCancellation()
        var req = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: body == nil ? 3 : 12)
        if path != "health" {
            req.setValue(token, forHTTPHeaderField: service == .drafts ? "x-capture-token" : "x-voice-token")
        }
        if let body {
            req.httpMethod = "POST"
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode)
        else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(R.self, from: data)
    }

    private struct Listing: Decodable { let destinations: [DraftDestination] }
    func destinations() async throws -> [DraftDestination] {
        let list: Listing = try await request("destinations")
        return list.destinations
    }

    // One POST only. A timeout, malformed reply or server error is ambiguous.
    // Ask for the receipt by ID before returning an uncertain outcome.
    private func submit<R: Decodable>(_ path: String, id: String, body: Data,
                                       matches: (R) -> Bool) async throws -> R {
        if let reply: R = try? await request(path, body: body), matches(reply) { return reply }
        let receipt: R = try await request("operations/" + id)
        guard matches(receipt) else { throw URLError(.badServerResponse) }
        return receipt
    }

    private struct Receipt: Decodable {
        let operationId, state: String
        let destination: DraftDestination
    }
    func stage(_ item: DraftSubmission) async throws -> Bool {
        let receipt: Receipt = try await submit("drafts", id: item.id, body: JSONEncoder().encode(item)) {
            $0.operationId == item.id && $0.destination == item.destination
        }
        return receipt.state == "staged" || receipt.state == "submitted"
    }

    func command(text: String, foregroundApp: String?) async throws -> CommandReply {
        struct Command: Encodable {
            let text: String
            let foregroundApp: String?
            let operationId = UUID().uuidString.lowercased()
            let hotkey = "command"
            let sentAt = Int64(Date().timeIntervalSince1970 * 1000)
        }
        let command = Command(text: text, foregroundApp: foregroundApp)
        let reply: CommandReply = try await submit("command", id: command.operationId,
                                                    body: JSONEncoder().encode(command)) {
            $0.operationId == command.operationId && $0.deliveryState == "completed"
        }
        return reply
    }
}

public enum VoiceCommand {
    public static func send(_ text: String, foregroundApp: String?) async -> (ok: Bool, message: String) {
        guard let endpoint = try? await CompanionEndpoint.connect(.voice) else {
            return (false, "Hermes voice unavailable")
        }
        do {
            let reply = try await endpoint.command(text: text, foregroundApp: foregroundApp)
            return (reply.ok, reply.detail ?? reply.outcome)
        } catch {
            return (false, "Command unverified. It may have started. Nothing was retried.")
        }
    }
}
