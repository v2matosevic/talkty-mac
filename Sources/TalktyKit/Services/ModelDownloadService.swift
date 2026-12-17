import Foundation
import CryptoKit

public struct DownloadProgress: Equatable, Sendable {
    public var bytesDownloaded: Int64
    public var totalBytes: Int64
    public var bytesPerSecond: Double
    public var retryAttempt: Int

    public init(bytesDownloaded: Int64, totalBytes: Int64, bytesPerSecond: Double, retryAttempt: Int) {
        self.bytesDownloaded = bytesDownloaded
        self.totalBytes = totalBytes
        self.bytesPerSecond = bytesPerSecond
        self.retryAttempt = retryAttempt
    }

    public var fraction: Double { totalBytes > 0 ? min(1, Double(bytesDownloaded) / Double(totalBytes)) : 0 }
    public var etaSeconds: Double? {
        guard bytesPerSecond > 0, totalBytes > bytesDownloaded else { return nil }
        return Double(totalBytes - bytesDownloaded) / bytesPerSecond
    }
}

/// Resume the partial file, then verify every byte before making a model visible.
public final class ModelDownloadService: @unchecked Sendable {
    public enum DownloadError: Error, CustomStringConvertible {
        case badResponse(Int)
        case tooSmall(Int64, Int64)
        case invalidDigest
        case cancelled
        public var description: String {
            switch self {
            case .badResponse(let c): return "Server returned HTTP \(c)"
            case .tooSmall(let got, let want): return "Incomplete download (\(got) of \(want) bytes)"
            case .invalidDigest: return "Download failed verification. Download again."
            case .cancelled: return "Download cancelled"
            }
        }
    }

    private let maxRetries = 5
    private let retryBaseDelay: TimeInterval = 2

    public init() {}

    /// Download `spec` to its final location, reporting progress. Resumes from a
    /// `.part` file if present. Throws on repeated failure or cancellation.
    public func download(_ spec: ModelSpec,
                         progress: @escaping @Sendable (DownloadProgress) -> Void) async throws {
        guard !spec.isCloud, let digest = spec.digest else { throw DownloadError.invalidDigest }
        let dest = spec.localURL
        let part = dest.appendingPathExtension("part")
        guard let url = URL(string: spec.url) else { throw DownloadError.badResponse(0) }

        var attempt = 0
        while true {
            do {
                try await attemptDownload(url: url, part: part, expected: spec.approxBytes,
                                          attempt: attempt, progress: progress)
                break
            } catch is CancellationError {
                throw DownloadError.cancelled
            } catch {
                attempt += 1
                Log.warning("Download attempt \(attempt) failed for \(spec.id): \(error)")
                if attempt >= maxRetries { throw error }
                try await Task.sleep(nanoseconds: UInt64(retryBaseDelay * Double(attempt) * 1_000_000_000))
            }
        }

        let size = (try FileManager.default.attributesOfItem(atPath: part.path)[.size] as? Int64) ?? 0
        guard size >= spec.approxBytes else { throw DownloadError.tooSmall(size, spec.approxBytes) }
        guard try Self.verify(part, digest: digest) else {
            // A corrupt prefix cannot be resumed successfully.
            try? FileManager.default.removeItem(at: part)
            throw DownloadError.invalidDigest
        }
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath: dest.path) {
            _ = try FileManager.default.replaceItemAt(dest, withItemAt: part)
        } else {
            try FileManager.default.moveItem(at: part, to: dest)
        }
        Log.info("Model downloaded: \(spec.id) (\(size) bytes)")
    }

    static func verify(_ url: URL, digest: String) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var sha = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            sha.update(data: chunk)
        }
        return sha.finalize().map { String(format: "%02x", $0) }.joined() == digest
    }

    public func deleteModel(_ spec: ModelSpec) {
        guard !spec.isCloud, !spec.fileName.isEmpty else { return }
        try? FileManager.default.removeItem(at: spec.localURL)
        try? FileManager.default.removeItem(at: spec.localURL.appendingPathExtension("part"))
    }

    private func attemptDownload(url: URL, part: URL, expected: Int64,
                                 attempt: Int,
                                 progress: @escaping @Sendable (DownloadProgress) -> Void) async throws {
        let fm = FileManager.default
        var existing: Int64 = (try? fm.attributesOfItem(atPath: part.path)[.size] as? Int64) ?? 0

        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        if existing > 0 { request.setValue("bytes=\(existing)-", forHTTPHeaderField: "Range") }

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 4 * 3600
        // Delegate-based streaming: URLSession hands us multi-KB Data chunks, so a
        // 1.5 GB model is a few thousand iterations — session.bytes(for:) yields one
        // UInt8 per iteration, i.e. >10^9 async-iterator steps per model download.
        let delegate = ChunkStreamDelegate()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }   // the session retains its delegate until invalidated

        let task = session.dataTask(with: request)
        let chunks = AsyncThrowingStream<Data, Error> { continuation in
            delegate.install(continuation)
            continuation.onTermination = { _ in task.cancel() }   // consumer bailed → stop the transfer
        }
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URLResponse, Error>) in
                delegate.awaitResponse(cont)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
        guard let http = response as? HTTPURLResponse else { throw DownloadError.badResponse(0) }

        // Determine total + whether the server honored the range request.
        var total = expected
        if let len = http.value(forHTTPHeaderField: "Content-Length"), let n = Int64(len) {
            total = http.statusCode == 206 ? existing + n : n
        }
        // Never truncate an existing partial download on an HTTP error.
        if http.statusCode == 416, existing > 0 { return } // already complete? check digest
        guard http.statusCode == 200 || http.statusCode == 206 else {
            throw DownloadError.badResponse(http.statusCode)
        }
        let handle: FileHandle
        if http.statusCode == 206 {
            guard http.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes \(existing)-") == true
            else { throw DownloadError.badResponse(206) }
            if existing == 0 { fm.createFile(atPath: part.path, contents: nil) }
            handle = try FileHandle(forWritingTo: part)
            try handle.seekToEnd()
        } else {
            // 200 (no resume) — start fresh.
            existing = 0
            fm.createFile(atPath: part.path, contents: nil)
            handle = try FileHandle(forWritingTo: part)
        }
        defer { try? handle.close() }

        var downloaded = existing
        let started = Date()
        var buffer = Data(); buffer.reserveCapacity(1 << 18)
        var lastReport = Date.distantPast

        for try await chunk in chunks {
            try Task.checkCancellation()
            buffer.append(chunk)
            if buffer.count >= (1 << 18) {
                try handle.write(contentsOf: buffer)
                downloaded += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                let now = Date()
                if now.timeIntervalSince(lastReport) > 0.2 {
                    lastReport = now
                    let speed = Double(downloaded - existing) / max(now.timeIntervalSince(started), 0.001)
                    progress(DownloadProgress(bytesDownloaded: downloaded, totalBytes: total,
                                              bytesPerSecond: speed, retryAttempt: attempt))
                }
            }
        }
        try Task.checkCancellation()
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            downloaded += Int64(buffer.count)
        }
        let speed = Double(downloaded - existing) / max(Date().timeIntervalSince(started), 0.001)
        progress(DownloadProgress(bytesDownloaded: downloaded, totalBytes: total,
                                  bytesPerSecond: speed, retryAttempt: attempt))
    }
}

/// Bridges URLSessionDataDelegate callbacks into an AsyncThrowingStream of Data
/// chunks plus a one-shot response continuation. Callbacks arrive on the session's
/// serial delegate queue; the lock covers the handoff from the requesting task.
private final class ChunkStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var responseContinuation: CheckedContinuation<URLResponse, Error>?

    func install(_ continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        lock.lock(); self.continuation = continuation; lock.unlock()
    }
    func awaitResponse(_ cont: CheckedContinuation<URLResponse, Error>) {
        lock.lock(); responseContinuation = cont; lock.unlock()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock(); let cont = responseContinuation; responseContinuation = nil; lock.unlock()
        cont?.resume(returning: response)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); let cont = continuation; lock.unlock()
        cont?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let respCont = responseContinuation; responseContinuation = nil
        let cont = continuation; continuation = nil
        lock.unlock()
        if let error {
            respCont?.resume(throwing: error)   // failed before any response arrived
            cont?.finish(throwing: error)
        } else {
            cont?.finish()
        }
    }
}
