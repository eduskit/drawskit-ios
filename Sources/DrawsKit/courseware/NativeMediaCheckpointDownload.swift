import Foundation

/// Raw-byte OS capability for Core's restore_checkpoint effect. No workspace parsing,
/// checksum, room identity, cursor, or driver decisions belong in this adapter.
final class NativeMediaCheckpointDownload: NSObject, URLSessionDataDelegate {
    typealias Import = (Data, String, () throws -> Void) throws -> String
    private let lock = NSLock()
    private var cancelled = false
    private let queue: OperationQueue
    private let configuration: URLSessionConfiguration
    private let request: URLRequest
    private let maxBytes: Int
    private let metadata: String
    private let importer: Import
    private let completion: (Result<String, Error>) -> Void
    private var session: URLSession?
    private var task: URLSessionDataTask?
    // Remaining fields are confined to queue, including importer and completion.
    private var body = Data()
    private var finished = false
    private var responseAccepted = false

    private static func error(_ message: String) -> Error {
        NSError(domain: "DrawsKit.MediaCheckpoint", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// plan is the unmodified payload supplied by the shared Core, not a capture
    /// interpreted by Swift. configuration is injectable only for transport tests.
    init(plan: [String: Any], configuration: URLSessionConfiguration = .ephemeral,
         importer: @escaping Import, completion: @escaping (Result<String, Error>) -> Void) throws {
        guard let text = plan["url"] as? String, let url = URL(string: text),
              ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil, url.fragment == nil,
              let number = plan["max_bytes"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue.rounded(.down) == number.doubleValue,
              number.doubleValue > 0, number.doubleValue < Double(Int.max),
              let metadata = plan["metadata"] as? [String: Any] else {
            throw Self.error("invalid_checkpoint_plan")
        }
        let configuration = configuration.copy() as! URLSessionConfiguration
        self.maxBytes = number.intValue
        self.metadata = String(decoding: try JSONSerialization.data(withJSONObject: metadata), as: UTF8.self)
        self.importer = importer
        self.completion = completion
        self.queue = OperationQueue()
        self.queue.name = "io.drawskit.media-checkpoint"
        self.queue.qualityOfService = .userInitiated
        self.queue.maxConcurrentOperationCount = 1
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        self.request = request
        self.configuration = configuration
        super.init()
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 15
    }

    func start() {
        queue.addOperation { [self] in
            guard !finished else { return }
            if isCancelled { finish(.failure(Self.error("checkpoint_download_cancelled"))); return }
            guard task == nil else { return }
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            self.session = session
            task = session.dataTask(with: request)
            task?.resume()
        }
    }

    /// Nonblocking on the caller (including UI) thread; completion always uses queue.
    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
        queue.addOperation { [self] in
            task?.cancel()
            finish(.failure(Self.error("checkpoint_download_cancelled")))
        }
    }

    private var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }; return cancelled
    }

    private func finish(_ result: Result<String, Error>) {
        guard !finished else { return }
        finished = true
        body.removeAll(keepingCapacity: false)
        session?.invalidateAndCancel()
        session = nil
        task = nil
        completion(result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
        finish(.failure(Self.error("checkpoint_redirect_not_allowed")))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard !finished, !isCancelled, let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            completionHandler(.cancel)
            finish(.failure(Self.error("checkpoint_download_failed"))); return
        }
        guard http.value(forHTTPHeaderField: "Content-Encoding") == nil else {
            completionHandler(.cancel)
            finish(.failure(Self.error("checkpoint_content_encoding_not_allowed"))); return
        }
        if let declared = http.value(forHTTPHeaderField: "Content-Length"),
           (declared.isEmpty || !declared.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) ||
            UInt64(declared) == nil || UInt64(declared)! > UInt64(maxBytes)) {
            completionHandler(.cancel)
            finish(.failure(Self.error("checkpoint_gzip_too_large"))); return
        }
        responseAccepted = true
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !finished else { return }
        guard !isCancelled else { finish(.failure(Self.error("checkpoint_download_cancelled"))); return }
        guard responseAccepted, data.count <= maxBytes - body.count else {
            finish(.failure(Self.error("checkpoint_gzip_too_large"))); return
        }
        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !finished else { return }
        guard !isCancelled else { finish(.failure(Self.error("checkpoint_download_cancelled"))); return }
        if let error { finish(.failure(error)); return }
        guard responseAccepted else { finish(.failure(Self.error("checkpoint_download_failed"))); return }
        do {
            // This worker does not deserialize/decompress the body. The caller must
            // check cancellation and its owning scope again inside its Engine lifetime lock.
            let reply = try importer(body, metadata) {
                if self.isCancelled { throw Self.error("checkpoint_download_cancelled") }
            }
            finish(.success(reply))
        } catch { finish(.failure(error)) }
    }
}
