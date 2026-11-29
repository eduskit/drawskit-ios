import Foundation
import AVFoundation
import CoreMedia
import os.log

private let mediaProgramLog = OSLog(subsystem: "io.drawskit", category: "MediaProgram")

/// AVFoundation picks the container from the file extension.
private enum PreparedMediaFile {
    static let suffixLimit = 5
    static let fallbackSuffix = "mp4"
    static let requestTimeout: TimeInterval = 20
    /// The local proxy resets most HTTP/3 range bodies. Try a fresh connection
    /// before telling the shared fetcher that this chunk failed.
    static let transportTries = 8
    static let seekTimeout: TimeInterval = 5
    static func suffix(for urlText: String) -> String {
        let raw = URL(string: urlText)?.pathExtension ?? ""
        let usable = !raw.isEmpty && raw.count <= suffixLimit
            && raw.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
        return usable ? raw.lowercased() : fallbackSuffix
    }
}

/// Main-thread native execution only. The bridge owns the reducer/FFI, and only
/// real AVPlayer state is reported as an observation. No service clocks here.
final class MediaProgramPlayerExecutor {
    private final class Entry {
        let key: String
        let instance: UInt64
        let player: AVPlayer
        var wantsPlay = false
        var rateMilli = 1000
        var seekTicket: UInt64 = 0
        var seeking = false
        var ended = false
        var failure = false
        var observer: NSObjectProtocol?
        var lastObservation: [String:Any]?
        var observationPending = false
        var readyReported = false
        var seekTimeout: DispatchWorkItem?
        var seekCompletion: ((Result<Void,Error>) -> Void)?
        /// Position requested before the item can seek. Applied once it can.
        var pendingPositionMs: Int64?
        /// A paused item does not decode a picture until preroll or play.
        var pictured = false
        var loggedStatus: String?
        init(key: String, instance: UInt64, url: URL?) {
            self.key = key; self.instance = instance
            player = url.map { AVPlayer(url: $0) } ?? AVPlayer()
        }
        func release() {
            seekTicket &+= 1
            let completion = seekCompletion; seekCompletion = nil
            completion?(.failure(MediaProgramBridgeError.closed))
            seekTimeout?.cancel(); seekTimeout = nil
            player.cancelPendingPrerolls()
            player.currentItem?.cancelPendingSeeks()
            player.pause(); player.replaceCurrentItem(with: nil)
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
        }
    }
    private final class PreparedFile {
        var generation: UInt64 = 0
        var attempt: UInt64 = 0
        var tasks: [Int64: URLSessionDataTask] = [:]
        let location: URL
        init(location: URL) { self.location = location }
        func cancelAll() {
            tasks.values.forEach { $0.cancel() }
            tasks.removeAll()
        }
    }
    private struct TransportIntent {
        var wantsPlay: Bool?
        var positionMs: Int64?
    }
    private var entries: [String: Entry] = [:]
    private var transportIntents: [String: TransportIntent] = [:]
    private var files: [String: PreparedFile] = [:]
    private var fetches: URLSession = MediaProgramPlayerExecutor.makeFetchSession()
    private static func makeFetchSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = PreparedMediaFile.requestTimeout
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 1
        // iOS 26 defaults the modern loader on. That loader upgrades this CDN
        // to HTTP/3, and the local proxy then resets the range body.
        if #available(iOS 18.4, *) {
            configuration.usesClassicLoadingMode = true
        }
        return URLSession(configuration: configuration)
    }
    private func replaceFetchSession() {
        let expired = fetches
        fetches = Self.makeFetchSession()
        DispatchQueue.main.async { expired.finishTasksAndInvalidate() }
    }
    private var timer: Timer?
    private(set) var closed = false
    private(set) var configured = false
    private var surfaceVisible = false
    private var backgroundPlaybackAllowed = false // Authoritative Core reply
    private var playbackVisible: Bool { surfaceVisible || backgroundPlaybackAllowed }
    private(set) var states: [[String: Any]] = []
    private(set) var programs: [[String: Any]] = []
    var onPresentation: (() -> Void)?
    var onControlRequest: (([String: Any]) -> Void)?
    var onError: ((String) -> Void)?
    private lazy var bridge = MediaProgramBridge(onReply: { [weak self] reply, completion in
        guard let self, !self.closed else { completion(.failure(MediaProgramBridgeError.closed)); return }
        self.receive(reply,completion:completion)
    }, onFatal: { [weak self] _ in
        self?.closed = true; self?.configured = false; self?.stopPlayers(); self?.onError?("media_program_bridge_failed")
    })

    private let authHeaders: (String) -> [String: String]
    init(authHeaders: @escaping (String) -> [String: String] = { _ in [:] }) {
        precondition(Thread.isMainThread)
        self.authHeaders = authHeaders
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.sample() }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
    }
    func prefetch(_ urls: [String]) {
        precondition(Thread.isMainThread)
        guard !closed, configured, !urls.isEmpty else { return }
        bridge.prefetch(urls) { [weak self] result in self?.handleCompletion(result) }
    }
    deinit {
        timer?.invalidate()
        // Explicit close is required by the owning main-thread view/session.
        for entry in entries.values { entry.release() }
    }
    func player(for key: String) -> AVPlayer? { precondition(Thread.isMainThread); return entries[key]?.player }
    func trustedEvent(_ json: String, completion: @escaping MediaProgramBridge.Completion) {
        precondition(Thread.isMainThread)
        guard !closed else { completion(.failure(MediaProgramBridgeError.closed)); return }
        // Every successful trusted ingress is a configuration or requires configured Core.
        // Input JSON, including a large Room bootstrap, is parsed only by the bridge worker.
        bridge.trustedEvent(json) { [weak self] result in
            if case let .success(reply) = result, reply["ok"] as? Bool == true { self?.configured = true }
            completion(result)
        }
    }
    func syncFrame(_ json: String, completion: MediaProgramBridge.Completion? = nil) {
        precondition(Thread.isMainThread)
        guard !closed else { completion?(.failure(MediaProgramBridgeError.closed)); return }
        bridge.syncFrame(json) { [weak self] result in self?.handleCompletion(result); completion?(result) }
    }
    /// Execute the opaque Core target, then read current AVPlayer properties on
    /// their owning thread. The completion is the Core probe result, not a command ACK.
    func applyAudioOutput(_ json: String, completion: @escaping MediaProgramBridge.Completion) {
        precondition(Thread.isMainThread)
        guard !closed else { completion(.failure(MediaProgramBridgeError.closed)); return }
        bridge.trustedEvent(json) { [weak self] result in
            guard let self, !self.closed else { completion(.failure(MediaProgramBridgeError.closed)); return }
            guard case let .success(reply) = result else { completion(result); return }
            guard reply["ok"] as? Bool == true else { completion(result); return }
            let observations = self.entries.values.map { entry in
                ["key":entry.key,"instance":entry.instance,"muted":entry.player.isMuted] as [String:Any]
            }
            self.bridge.probeAudioOutput(targetJSON:json,observations:observations,completion:completion)
        }
    }
    func setSurfaceVisible(_ visible: Bool, completion: MediaProgramBridge.Completion? = nil) {
        precondition(Thread.isMainThread)
        guard !closed else { completion?(.failure(MediaProgramBridgeError.closed)); return }
        surfaceVisible = visible
        if visible {
            for entry in entries.values where entry.wantsPlay && !entry.seeking && entry.player.currentItem != nil {
                entry.player.playImmediately(atRate: Float(entry.rateMilli) / 1000)
            }
        } else if !backgroundPlaybackAllowed {
            entries.values.forEach { $0.player.pause() }
        }
        bridge.policy(["type":"visibility","visible":visible]) { [weak self] result in
            self?.handleCompletion(result); completion?(result)
        }
    }
    /// Classroom clock play/pause/seek. Applied on the player directly.
    /// The room control bridge stays closed until a program is configured.
    func applyClassroomTransport(_ commands: [[String: Any]]) {
        precondition(Thread.isMainThread)
        guard !closed else { return }
        for command in commands {
            guard let key = command["key"] as? String, let type = command["type"] as? String else { continue }
            var intent = transportIntents[key] ?? TransportIntent()
            switch type {
            case "play": intent.wantsPlay = true
            case "pause": intent.wantsPlay = false
            case "seek":
                guard let position = (command["position_ms"] as? NSNumber)?.int64Value else { continue }
                intent.positionMs = position
            default: continue
            }
            if let entry = entries[key] {
                transportIntents[key] = nil
                applyTransport(intent, to: entry)
            } else {
                transportIntents[key] = intent
            }
        }
    }
    func control(key: String, instance: UInt64? = nil, action: [String: Any]) {
        precondition(Thread.isMainThread)
        guard !closed else { onError?("media_program_closed"); return }
        bridge.control(key:key,instance:instance,value:action,completion:handleCompletion)
    }
    func policy(field: String, enabled: Bool, completion: MediaProgramBridge.Completion? = nil) {
        precondition(Thread.isMainThread)
        guard !closed else { completion?(.failure(MediaProgramBridgeError.closed)); return }
        bridge.policy(["type":"set_policy","field":field,"enabled":enabled]) { [weak self] result in
            self?.handleCompletion(result); completion?(result)
        }
    }
    func close(completion: @escaping () -> Void = {}) {
        precondition(Thread.isMainThread)
        closed = true; configured = false; stopPlayers(); bridge.close(completion: completion)
    }
    private func stopPlayers() {
        precondition(Thread.isMainThread)
        timer?.invalidate(); timer = nil
        entries.values.forEach { $0.release() }; entries.removeAll()
        transportIntents.removeAll()
        states = []; programs = []; onPresentation?()
    }
    private func handleCompletion(_ result: Result<MediaProgramBridge.Reply, Error>) {
        if case .failure = result, !closed { onError?("media_program_operation_failed") }
    }
    private func receive(_ reply: MediaProgramBridge.Reply, completion: @escaping (Result<Void,Error>) -> Void) {
        precondition(Thread.isMainThread)
        guard !closed else { completion(.failure(MediaProgramBridgeError.closed)); return }
        guard let backgroundAllowed = reply["background_playback_allowed"] as? Bool else {
            completion(.failure(MediaProgramBridgeError.invalidReply)); return
        }
        backgroundPlaybackAllowed = backgroundAllowed
        states = reply["players"] as? [[String:Any]] ?? []
        programs = reply["programs"] as? [[String:Any]] ?? []
        let commands = reply["commands"] as? [[String:Any]] ?? []
        let batch = NativeMediaExecutionBatch(count:commands.count,completion:completion)
        for (index,command) in commands.enumerated() {
            execute(command) { batch.finish(index,$0) }
        }
        if reply["ok"] as? Bool == false { onError?(reply["error"] as? String ?? "media_program_rejected") }
        onPresentation?()
    }
    private func execute(_ command: [String:Any], completion: @escaping (Result<Void,Error>) -> Void) {
        guard let type = command["type"] as? String else { completion(.failure(MediaProgramBridgeError.invalidReply)); return }
        if type == "request_control" {
            guard let request = command["request"] as? [String:Any] else { completion(.failure(MediaProgramBridgeError.invalidReply)); return }
            onControlRequest?(request); completion(.success(())); return
        }
        if type == "fetch_range" || type == "cancel_fetch" || type == "discard_prepared" || type == "open_prepared" {
            handleFetch(command, type: type, completion: completion); return
        }
        if type == "create" {
            guard let state = command["player"] as? [String: Any], let source = state["source"] as? [String: Any],
                  let key = source["key"] as? String, let instance = (state["instance"] as? NSNumber)?.uint64Value,
                  let text = source["url"] as? String, let url = URL(string: text) else { completion(.failure(MediaProgramBridgeError.invalidEvent)); return }
            entries.removeValue(forKey: key)?.release()
            let remote = text.hasPrefix("http://") || text.hasPrefix("https://")
            let entry = Entry(key: key, instance: instance, url: remote ? nil : url)
            entry.player.isMuted = state["muted"] as? Bool ?? false
            entry.player.volume = Float((state["volume"] as? NSNumber)?.intValue ?? 100) / 100
            entry.observer = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: entry.player.currentItem, queue: .main) { [weak self, weak entry] _ in
                guard let self, let entry, self.entries[key] === entry else { return }
                entry.ended = true; entry.wantsPlay = false; self.sample()
            }
            entries[key] = entry
            if let intent = transportIntents.removeValue(forKey: key) {
                applyTransport(intent, to: entry)
            }
            completion(.success(())); return
        }
        guard let key = command["key"] as? String, let entry = entries[key],
              entry.instance == (command["instance"] as? NSNumber)?.uint64Value else { completion(.failure(MediaProgramBridgeError.invalidReply)); return }
        switch type {
        case "remove": entries.removeValue(forKey: key)?.release()
        case "play":
            // A play command is not a replay. Keep real EOS until a seek/new
            // generation repositions this item, including a slightly late clock.
            if entry.ended { completion(.success(())); return }
            entry.wantsPlay = true; entry.ended = false
            if !entry.seeking && playbackVisible { entry.player.playImmediately(atRate: Float(entry.rateMilli) / 1000) }
        case "pause": entry.wantsPlay = false; entry.player.pause()
        case "set_rate":
            entry.rateMilli = (command["rate_milli"] as? NSNumber)?.intValue ?? 1000
            if entry.wantsPlay && !entry.seeking && playbackVisible { entry.player.rate = Float(entry.rateMilli) / 1000 }
        case "mute": entry.player.isMuted = command["muted"] as? Bool ?? false
        case "volume": entry.player.volume = Float((command["volume"] as? NSNumber)?.intValue ?? 100) / 100
        case "seek":
            guard let position = (command["position_ms"] as? NSNumber)?.int64Value else { completion(.failure(MediaProgramBridgeError.invalidReply)); return }
            entry.pendingPositionMs = position
            entry.ended = false
            // No item yet (remote file still downloading) or the item is not
            // seekable. Ack now so the room driver keeps stepping, and seek
            // once AVPlayer can accept it. A native seek failure must not
            // close the board; the next observation retries the position.
            guard entry.player.currentItem?.status == .readyToPlay else {
                completion(.success(())); return
            }
            beginSeek(entry, position: position, completion: completion)
            return
        default: completion(.failure(MediaProgramBridgeError.invalidReply)); return
        }
        if type == "mute", entry.player.isMuted != (command["muted"] as? Bool) { completion(.failure(MediaProgramBridgeError.executionFailed)); return }
        completion(.success(()))
    }
    /// Native seek. The command is acknowledged even when AVPlayer rejects it,
    /// and `pendingPositionMs` stays set so the next sample retries.
    /// A newer seek replaces the in-flight one. The replaced command is
    /// acknowledged: a remote stroke syncs the frame twice, and failing the
    /// first seek closes the room.
    private func beginSeek(_ entry: Entry, position: Int64, completion: @escaping (Result<Void, Error>) -> Void) {
        let key = entry.key
        entry.seekTicket &+= 1
        let ticket = entry.seekTicket
        let previous = entry.seekCompletion
        entry.seekCompletion = completion
        entry.seekTimeout?.cancel()
        let timeout = DispatchWorkItem { [weak self, weak entry] in
            guard let self, let entry, !self.closed, self.entries[key] === entry, entry.seekTicket == ticket, entry.seeking else { return }
            entry.seekTicket &+= 1
            entry.seeking = false
            entry.player.currentItem?.cancelPendingSeeks()
            let completion = entry.seekCompletion
            entry.seekCompletion = nil
            self.publishObservations()
            completion?(.success(()))
        }
        entry.seekTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + PreparedMediaFile.seekTimeout, execute: timeout)
        entry.seeking = true
        entry.ended = false
        entry.player.cancelPendingPrerolls()
        entry.player.currentItem?.cancelPendingSeeks()
        entry.player.seek(to: CMTime(value: position, timescale: 1000), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak entry] finished in
            DispatchQueue.main.async {
                guard let self, let entry, !self.closed, self.entries[key] === entry, entry.seekTicket == ticket else { return }
                let finish: (Bool) -> Void = { applied in
                    entry.seeking = false
                    entry.seekTimeout?.cancel()
                    entry.seekTimeout = nil
                    if applied { entry.pendingPositionMs = nil }
                    if applied, entry.wantsPlay, self.playbackVisible {
                        entry.player.playImmediately(atRate: Float(entry.rateMilli) / 1000)
                    }
                    let completion = entry.seekCompletion
                    entry.seekCompletion = nil
                    self.publishObservations()
                    completion?(.success(()))
                }
                if finished, !entry.wantsPlay, self.playbackVisible, entry.player.status == .readyToPlay, entry.player.rate == 0 {
                    entry.player.preroll(atRate: Float(entry.rateMilli) / 1000) { [weak self, weak entry] ready in
                        DispatchQueue.main.async {
                            guard let self, let entry, !self.closed, self.entries[key] === entry, entry.seekTicket == ticket else { return }
                            entry.seeking = false
                            entry.seekTimeout?.cancel()
                            entry.seekTimeout = nil
                            if ready { entry.pendingPositionMs = nil }
                            if ready, entry.wantsPlay, self.playbackVisible {
                                entry.player.playImmediately(atRate: Float(entry.rateMilli) / 1000)
                            }
                            let completion = entry.seekCompletion
                            entry.seekCompletion = nil
                            self.publishObservations()
                            completion?(.success(()))
                        }
                    }
                } else {
                    finish(finished)
                }
            }
        }
        // After the new seek is armed. The replaced command only kept the
        // position; the latest seek reports the real outcome.
        if let previous {
            DispatchQueue.main.async { previous(.success(())) }
        }
    }
    private func applyTransport(_ intent: TransportIntent, to entry: Entry) {
        if let position = intent.positionMs {
            entry.pendingPositionMs = position
            entry.ended = false
            if entry.player.currentItem?.status == .readyToPlay, entry.player.status == .readyToPlay, !entry.seeking {
                beginSeek(entry, position: position, completion: { _ in })
            }
        }
        if let wants = intent.wantsPlay {
            if wants, entry.ended, intent.positionMs == nil { return }
            entry.wantsPlay = wants
            if wants { entry.ended = false }
            if wants, !entry.seeking, playbackVisible, entry.player.currentItem != nil {
                entry.player.playImmediately(atRate: Float(entry.rateMilli) / 1000)
            } else if !wants {
                entry.player.pause()
            }
        }
    }
    private func handleFetch(_ command: [String: Any], type: String, completion: @escaping (Result<Void, Error>) -> Void) {
        guard let urlText = command["url"] as? String else { completion(.failure(MediaProgramBridgeError.invalidEvent)); return }
        switch type {
        case "cancel_fetch":
            let generation = (command["generation"] as? NSNumber)?.uint64Value ?? 0
            if let file = files[urlText], file.generation == generation {
                file.generation = 0
                file.cancelAll()
            }
        case "discard_prepared":
            if let file = files.removeValue(forKey: urlText) {
                file.cancelAll()
                try? FileManager.default.removeItem(at: file.location)
            }
        case "open_prepared":
            guard let key = command["key"] as? String, let entry = entries[key],
                  entry.instance == (command["instance"] as? NSNumber)?.uint64Value,
                  let file = files[urlText] else { break }
            os_log("open_prepared %{public}@ file=%{public}@", log: mediaProgramLog, type: .info, key, file.location.path)
            let item = AVPlayerItem(url: file.location)
            entry.pictured = false
            entry.player.replaceCurrentItem(with: item)
            if let observer = entry.observer { NotificationCenter.default.removeObserver(observer) }
            entry.observer = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self, weak entry] _ in
                guard let self, let entry, self.entries[entry.key] === entry else { return }
                entry.ended = true; entry.wantsPlay = false; self.sample()
            }
        default:
            startRange(urlText, command: command, transportTry: 0)
        }
        completion(.success(()))
    }
    private func startRange(_ urlText: String, command: [String: Any], transportTry: Int) {
        guard let remote = URL(string: urlText),
              let start = (command["start"] as? NSNumber)?.int64Value,
              let end = (command["end"] as? NSNumber)?.int64Value,
              let generation = (command["generation"] as? NSNumber)?.uint64Value else { return }
        let file = files[urlText] ?? {
            let suffix = PreparedMediaFile.suffix(for: urlText)
            let location = FileManager.default.temporaryDirectory.appendingPathComponent("drawskit-\(UUID().uuidString).\(suffix)")
            FileManager.default.createFile(atPath: location.path, contents: nil)
            let created = PreparedFile(location: location)
            files[urlText] = created
            return created
        }()
        file.tasks[start]?.cancel()
        file.generation = generation
        file.attempt &+= 1
        let attempt = file.attempt
        var request = URLRequest(url: remote)
        if #available(iOS 14.5, *) {
            request.assumesHTTP3Capable = false
        }
        request.timeoutInterval = PreparedMediaFile.requestTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        for (name, value) in authHeaders(urlText) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        os_log("fetch_range %{public}@ bytes=%lld-%lld", log: mediaProgramLog, type: .info, urlText, start, end)
        let task = fetches.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self, file.generation == generation else { return }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let body = data ?? Data()
                let transport = error != nil || status == 0
                var total: Int64? = nil
                if let header = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range"),
                   let slash = header.split(separator: "/").last, let value = Int64(slash) {
                    total = value
                } else if status == 200 {
                    total = Int64(body.count)
                }
                if transport {
                    // Refresh URLSession on transport reset; retry scheduling stays solely in Core FetchBook.
                    self.replaceFetchSession()
                }
                let accepted = !transport && (status == 200 || status == 206) && !body.isEmpty && (status != 200 || start == 0)
                os_log(
                    "fetch_result %{public}@ status=%d len=%d transport=%{public}@",
                    log: mediaProgramLog,
                    type: .info,
                    urlText,
                    status,
                    accepted ? body.count : 0,
                    transport ? "true" : "false"
                )
                if accepted, let handle = try? FileHandle(forWritingTo: file.location) {
                    defer { try? handle.close() }
                    let cursor = handle.seekToEndOfFile()
                    let tail = UInt64(start) + UInt64(body.count)
                    if cursor < tail { try? handle.truncate(atOffset: tail) }
                    try? handle.seek(toOffset: UInt64(start))
                    handle.write(body)
                }
                if file.attempt == attempt { file.tasks[start] = nil }
                let payload: [String: Any] = [
                    "type": "fetch_result", "url": urlText, "generation": NSNumber(value: generation),
                    "start": start, "len": accepted ? body.count : 0,
                    "total": total.map { NSNumber(value: $0) } ?? NSNull(),
                    "http_status": status > 0 ? status : NSNull(), "transport_error": transport,
                ]
                self.bridge.reportFetch(payload) { [weak self] result in self?.handleCompletion(result) }
            }
        }
        file.tasks[start] = task
        task.resume()
    }
    private func sample() {
        precondition(Thread.isMainThread)
        guard !closed else { return }
        for entry in entries.values {
            guard let pending = entry.pendingPositionMs, !entry.seeking,
                  entry.player.currentItem?.status == .readyToPlay,
                  entry.player.status == .readyToPlay else { continue }
            beginSeek(entry, position: pending, completion: { _ in })
        }
        for entry in entries.values where !entry.pictured && !entry.seeking {
            guard entry.player.currentItem?.status == .readyToPlay,
                  entry.player.status == .readyToPlay else { continue }
            entry.pictured = true
            let rate = Float(entry.rateMilli) / 1000
            if entry.wantsPlay && playbackVisible {
                entry.player.playImmediately(atRate: rate)
            } else {
                entry.player.preroll(atRate: rate) { _ in }
            }
        }
        for entry in entries.values where entry.pictured && entry.wantsPlay && !entry.seeking && playbackVisible && entry.player.currentItem != nil && entry.player.timeControlStatus != .playing {
            entry.player.playImmediately(atRate: Float(entry.rateMilli) / 1000)
        }
        publishObservations()
    }
    private func publishObservations() {
        precondition(Thread.isMainThread)
        guard !closed else { return }
        for entry in entries.values where !entry.observationPending {
            guard let item = entry.player.currentItem else { continue }
            let duration = item.duration.seconds
            let position = entry.player.currentTime().seconds
            let oversized = duration.isFinite && duration > 604800
            let status: String
            if entry.failure || oversized || item.status == .failed || entry.player.status == .failed { status = "error" }
            else if item.status != .readyToPlay || entry.player.status != .readyToPlay || entry.seeking || (entry.wantsPlay && entry.player.timeControlStatus == .waitingToPlayAtSpecifiedRate) { status = "loading" }
            else if entry.ended { status = "ended" }
            else if entry.player.timeControlStatus == .playing { status = "playing" }
            else { status = entry.readyReported ? "paused" : "ready" }
            if entry.loggedStatus != status {
                entry.loggedStatus = status
                os_log("item %{public}@ status=%{public}@", log: mediaProgramLog, type: .info, entry.key, status)
            }
            let event: [String: Any] = [
                "type": "observe", "key": entry.key, "instance": entry.instance,
                "status": status, "error": status == "error" ? "resource" as Any : NSNull(),
                "native_error_code": (item.error ?? entry.player.error).map { ($0 as NSError).code as Any } ?? NSNull(),
                "position_ms": Self.milliseconds(position), "duration_ms": Self.milliseconds(duration),
                "seekable": item.status == .readyToPlay && !oversized && duration.isFinite && duration > 0,
                "muted": entry.player.isMuted, "volume": Int((entry.player.volume * 100).rounded()),
            ]
            if let previous = entry.lastObservation, NSDictionary(dictionary:previous).isEqual(to:event) { continue }
            entry.observationPending = true
            bridge.observe(event) { [weak self, weak entry] result in
                guard let self, let entry, self.entries[entry.key] === entry else { return }
                entry.observationPending = false
                if case .success = result { entry.lastObservation = event; if status == "ready" { entry.readyReported = true } }
                self.handleCompletion(result)
            }
        }
    }
    private static func milliseconds(_ value: Double) -> UInt64 {
        guard value.isFinite, value > 0 else { return 0 }
        return UInt64(min(value * 1000, 604800000).rounded(.down))
    }
}
