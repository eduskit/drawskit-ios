import Foundation

/// An OS cancellation signal, not a playback/session state machine. A capability
/// installs one nonblocking cancellation hook (URLSessionTask.cancel, etc.).
final class NativeRoomEffectCancellation {
    private let lock = NSLock()
    private var cancelled = false
    private var handler: (() -> Void)?
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func check() throws { if isCancelled { throw NativeRoomSessionDriver.error("media_driver_cancelled") } }
    func install(_ handler: @escaping () -> Void) {
        lock.lock()
        precondition(self.handler == nil, "one_cancellation_hook_per_effect")
        let immediate = cancelled
        if !immediate { self.handler = handler }
        lock.unlock()
        if immediate { handler() }
    }
    func cancel() {
        lock.lock()
        guard !cancelled else { lock.unlock(); return }
        cancelled = true
        let handler = self.handler; self.handler = nil
        lock.unlock()
        handler?()
    }
}

/// Foundation effect dispatcher for the shared Rust Room driver. Swift stores
/// only OS job/token association, delivery results and callback lifetime. Core
/// selects phases, requests, cursors, clocks, audio ACKs and cleanup effects.
final class NativeRoomSessionDriver {
    typealias Reply = [String: Any]
    typealias Completion = (Result<Reply, Error>) -> Void
    struct Ports {
        // Called only on worker. Includes the owning Engine lifetime lock.
        let orderedCut: (Reply) throws -> Reply
        // Must return promptly; callback may arrive from any thread. Capability
        // implementations own frame handoff and must return actual OS receipts.
        let execute: (Reply, NativeRoomEffectCancellation, Bool, @escaping (Result<Any, Error>) -> Void) -> Void
        let assertCurrent: () throws -> Void
        // Nonblocking, thread-safe scoped gate/quiescence request. Core still
        // requires the stop_media effect's actual stop acknowledgement.
        let quiesce: () -> Void
        // Worker callbacks. UI consumers must dispatch prepared values to main.
        let onReady: (Bool) -> Void
        let onRetired: () -> Void
        let now: () -> Int64
    }
    private final class Job {
        let cancellation = NativeRoomEffectCancellation()
        var result: Reply?
        var timer: DispatchSourceTimer?
    }
    private let ports: Ports
    private let worker = DispatchQueue(label: "io.drawskit.room-driver", qos: .userInitiated)
    private let lock = NSLock()
    private var retiring = false
    // All remaining state is confined to worker.
    private var identity: String?
    private var started = false
    private var openAttempted = false
    private var settled = false
    private var closing = false
    private var completedToken: Int64 = 0
    private var jobs: [Int64: Job] = [:]
    private var operation: Completion?
    private var closeCompletions: [Completion] = []
    private static let maximumCloseWaiters = 32
    private var projection: Bool?
    private var lastReply: Reply = [:]
    private let timeoutMs: Int64

    init(ports: Ports, timeoutMs: Int64 = 20_000) {
        self.ports = ports
        self.timeoutMs = max(1, min(timeoutMs, 20_000))
    }
    deinit {
        if !isRetiring { ports.quiesce() }
        for job in jobs.values { job.timer?.setEventHandler {}; job.timer?.cancel(); job.cancellation.cancel() }
    }
    static func error(_ text: String) -> Error {
        NSError(domain: "DrawsKit.RoomDriver", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }
    private var isRetiring: Bool { lock.lock(); defer { lock.unlock() }; return retiring }
    private func retireGate() {
        lock.lock(); let first = !retiring; retiring = true; lock.unlock()
        if first { ports.quiesce() }
    }
    private func ready(_ value: Bool) {
        if projection != value { projection = value; ports.onReady(value) }
    }
    func open(supportsRate: Bool, completion: @escaping Completion) {
        worker.async { [self] in
            guard !started, !isRetiring else { completion(.failure(Self.error("media_driver_already_started"))); return }
            started = true
            perform(["operation":"open", "supports_rate":supportsRate], completion:completion)
        }
    }
    /// Optional remote program delta is forwarded verbatim; Core owns epoch/session/gap policy.
    func step(delta: [String: Any]? = nil, completion: @escaping Completion) {
        worker.async { [self] in
            guard let identity, !isRetiring, !settled else { completion(.failure(Self.error("media_driver_not_open"))); return }
            var request: Reply = ["operation":"step", "driver_id":identity]
            if let delta { request["delta"] = delta }
            perform(request, completion:completion)
        }
    }
    private func perform(_ request: Reply, completion: @escaping Completion) {
        guard operation == nil, !closing else { completion(.failure(Self.error("media_driver_inflight"))); return }
        operation = completion
        do {
            try ports.assertCurrent()
            if isRetiring { throw Self.error("media_driver_cancelled") }
            consume(try core(request))
        }
        catch { fail(error) }
    }
    private func core(_ request: Reply) throws -> Reply {
        var request = request; request["now_ms"] = ports.now()
        if request["operation"] as? String == "open" { openAttempted = true }
        let reply = try ports.orderedCut(["operation":"drive_room_session", "request":request])
        guard reply["ok"] as? Bool == true else { throw Self.error(reply["error"] as? String ?? "invalid_media_driver_reply") }
        guard let id = reply["driver_id"] as? String else { throw Self.error("media_driver_identity_unavailable") }
        if let identity, identity != id { throw Self.error("foreign_media_driver_reply") }
        identity = id
        lastReply = reply
        return reply
    }
    /// Any thread; never waits for FFI, HTTP, or main-thread player callbacks.
    func close(completion: @escaping Completion) {
        retireGate()
        worker.async { [self] in
            if settled { completion(.success(lastReply)); return }
            guard closeCompletions.count < Self.maximumCloseWaiters else {
                completion(.failure(Self.error("media_driver_close_capacity"))); return
            }
            closeCompletions.append(completion)
            beginClose()
        }
    }
    private func beginClose() {
        retireGate(); ready(false)
        if closing { return }
        closing = true
        if let completion = operation { operation = nil; completion(.failure(Self.error("media_driver_cancelled"))) }
        guard let identity else {
            if openAttempted {
                closeFailed(Self.error("media_driver_identity_unavailable"))
            } else {
                finishRetirement(["ok":true,"closed":true,"settled":true,"ready":false])
            }
            return
        }
        do { consume(try core(["operation":"close", "driver_id":identity])) }
        catch { closeFailed(error) }
    }
    private func fail(_ error: Error) {
        if let completion = operation { operation = nil; completion(.failure(error)) }
        if closing { closeFailed(error) } else { beginClose() }
    }
    private func closeFailed(_ error: Error) {
        closing = false
        notifyClose(.failure(error))
        // No onRetired: the Core lease remains held until cleanup is settled.
    }
    private func finishRetirement(_ reply: Reply) {
        guard !settled else { return }
        settled = true; closing = false; lastReply = reply; ready(false)
        for job in jobs.values { job.timer?.setEventHandler {}; job.timer?.cancel(); job.cancellation.cancel() }
        jobs.removeAll()
        ports.onRetired()
        notifyClose(.success(reply))
    }
    /// Only completion registration is coalesced; Core still owns cleanup and
    /// the settled receipt. A failed attempt fails every caller, not retirement.
    private func notifyClose(_ result:Result<Reply,Error>) {
        let completions=closeCompletions
        closeCompletions.removeAll(keepingCapacity:true)
        for completion in completions { completion(result) }
    }
    private func consume(_ reply: Reply) {
        if let token = (reply["cancel_token"] as? NSNumber)?.int64Value {
            if let job = jobs[token] {
                job.cancellation.cancel()
                // A failed Core delivery keeps the original result; close must
                // redeliver it instead of repeating HTTP/player side effects.
                if job.result != nil { report(token, job) }
            } else if token > completedToken {
                worker.async { [self] in
                    do { consume(try complete(token, ["ok":false,"data":NSNull(),"error":"media_driver_cancelled"])) }
                    catch { fail(error) }
                }
            }
        }
        if reply["closed"] as? Bool == true {
            retireGate(); ready(false)
            if let completion = operation { operation = nil; completion(.failure(Self.error(reply["failure"] as? String ?? "media_driver_closed"))) }
        } else if isRetiring { beginClose(); return }
        if let effect = reply["effect"] as? Reply {
            execute(effect, cleanup:reply["closed"] as? Bool == true)
            return
        }
        if reply["settled"] as? Bool == true, reply["closed"] as? Bool == true {
            finishRetirement(reply)
        } else if reply["closed"] as? Bool == true {
            if reply["waiting_for_io"] as? Bool == true, let identity {
                // close may return a status-only receipt while a cleanup result
                // awaits redelivery. Read Core's pending token; never redo I/O.
                do { consume(try core(["operation":"status","driver_id":identity])) }
                catch { fail(error) }
                return
            }
            if jobs.isEmpty { closeFailed(Self.error(reply["failure"] as? String ?? "media_driver_cleanup_unsettled")) }
        } else if reply["ready"] as? Bool == true, reply["can_step"] as? Bool == true {
            ready(true)
            if isRetiring { beginClose(); return }
            if let completion = operation { operation = nil; completion(.success(reply)) }
        } else {
            fail(Self.error(reply["failure"] as? String ?? "media_driver_not_ready"))
        }
    }
    private func execute(_ effect: Reply, cleanup: Bool) {
        guard let token = (effect["token"] as? NSNumber)?.int64Value,
              let deadline = (effect["deadline_ms"] as? NSNumber)?.int64Value else {
            fail(Self.error("invalid_media_driver_effect")); return
        }
        if let job = jobs[token] {
            if job.result != nil { report(token, job) }
            return
        }
        if token <= completedToken { return }
        let job = Job(); jobs[token] = job
        let until = deadline.subtractingReportingOverflow(ports.now())
        let remaining = until.overflow ? 1 : max(1, min(timeoutMs, until.partialValue))
        let timer = DispatchSource.makeTimerSource(queue:worker)
        timer.setEventHandler { [weak self, weak job] in
            guard let self, let job, self.jobs[token] === job, job.result == nil else { return }
            job.cancellation.cancel()
            self.deliver(token, job, .failure(Self.error("media_driver_io_timeout")))
        }
        job.timer = timer
        timer.schedule(deadline:.now() + .milliseconds(Int(remaining)))
        timer.resume()
        do {
            if !cleanup { try ports.assertCurrent(); if isRetiring { throw Self.error("media_driver_cancelled") } }
            ports.execute(effect, job.cancellation, cleanup) { [weak self, weak job] result in
                guard let self, let job else { return }
                self.worker.async { [self, job] in self.deliver(token, job, result) }
            }
        } catch { deliver(token, job, .failure(error)) }
    }
    private func deliver(_ token: Int64, _ job: Job, _ result: Result<Any, Error>) {
        guard jobs[token] === job, job.result == nil else { return }
        job.timer?.setEventHandler {}; job.timer?.cancel(); job.timer = nil
        switch result {
        case .success(let data):
            if JSONSerialization.isValidJSONObject(["data":data]) { job.result = ["ok":true,"data":data] }
            else { job.result = ["ok":false,"data":NSNull(),"error":"invalid_media_driver_host_result"] }
        case .failure(let error): job.result = ["ok":false,"data":NSNull(),"error":error.localizedDescription]
        }
        report(token, job)
    }
    private func complete(_ token: Int64, _ result: Reply) throws -> Reply {
        guard let identity else { throw Self.error("media_driver_identity_unavailable") }
        return try core(["operation":"complete","driver_id":identity,"token":token,"result":result])
    }
    private func report(_ token: Int64, _ job: Job) {
        guard jobs[token] === job, let result = job.result else { return }
        do {
            let reply = try complete(token, result)
            jobs.removeValue(forKey:token); completedToken = max(completedToken, token)
            consume(reply)
        } catch { fail(error) }
    }
}
