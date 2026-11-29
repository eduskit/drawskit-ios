import Foundation

@_silgen_name("wb_media_runtime_create") private func mediaRuntimeCreate() -> OpaquePointer?
@_silgen_name("wb_media_runtime_destroy") private func mediaRuntimeDestroy(_ handle: OpaquePointer?)
@_silgen_name("wb_media_runtime_handle_json") private func mediaRuntimeHandle(_ handle: OpaquePointer?, _ event: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
@_silgen_name("wb_media_sources_reconcile_json") private func mediaSources(_ previous: UnsafePointer<CChar>?, _ frame: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
@_silgen_name("wb_engine_free_string") private func mediaStringFree(_ value: UnsafeMutablePointer<CChar>?)

enum MediaProgramBridgeError: Error, Equatable {
    case closed, overflow, invalidEvent, invalidReply, unavailable, notConfigured, executionFailed, seekFailed
}

/// Native ownership and all JSON work stay on one queue. No UIKit or AVPlayer
/// enters this layer. The caller must supply a serial delivery queue.
final class MediaProgramBridge {
    typealias Reply = [String: Any]
    typealias Completion = (Result<Reply, Error>) -> Void
    private final class NativeState {
        var handle: OpaquePointer?
        var inventory: String?
        var players: [[String: Any]] = []
        var configured = false
        func open() throws {
            if handle == nil { handle = mediaRuntimeCreate() }
            if handle == nil { throw MediaProgramBridgeError.unavailable }
        }
        func close() {
            if let handle { mediaRuntimeDestroy(handle) }
            handle = nil; inventory = nil; players = []; configured = false
        }
        func handleEvent(_ json: String) throws -> String {
            try open()
            guard let raw = json.withCString({ mediaRuntimeHandle(handle, $0) }) else { throw MediaProgramBridgeError.unavailable }
            defer { mediaStringFree(raw) }
            return String(cString: raw)
        }
        func sources(_ json: String) throws -> [String: Any] {
            let raw = json.withCString { frame in
                inventory.map { previous in previous.withCString { mediaSources($0, frame) } } ?? mediaSources(nil, frame)
            }
            guard let raw else { throw MediaProgramBridgeError.unavailable }
            defer { mediaStringFree(raw) }
            return try MediaProgramBridge.object(String(cString: raw))
        }
    }
    private struct Pending { var bytes: Int; let completion: Completion }
    private let worker = DispatchQueue(label: "io.drawskit.media-program")
    private let native = NativeState()
    private let lock = NSLock()
    private var pending: [UUID: Pending] = [:]
    private var pendingBytes = 0
    private var closed = false
    private let delivery: DispatchQueue
    private let onReply: (Reply, @escaping (Result<Void,Error>) -> Void) -> Void
    private let onFatal: (Error) -> Void
    private static let eventBytes = 1024 * 1024
    private static let frameBytes = 64 * 1024 * 1024

    init(delivery: DispatchQueue = .main, onReply: @escaping (Reply, @escaping (Result<Void,Error>) -> Void) -> Void, onFatal: @escaping (Error) -> Void) {
        self.delivery = delivery; self.onReply = onReply; self.onFatal = onFatal
    }
    var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }
    deinit {
        let native = native
        worker.async { native.close() }
    }

    func trustedEvent(_ json: String, completion: @escaping Completion) {
        submit(json, limit: Self.eventBytes, completion: completion) { native in
            let event = try Self.object(json)
            guard let type = event["type"] as? String,
                  ["configure_room_program", "room_program", "command_receipt", "configure_program", "bind_program", "presentation_time", "program", "background_playback", "program_playback_output", "program_audio_output"].contains(type)
            else { throw MediaProgramBridgeError.invalidEvent }
            let reply = try native.handleEvent(json)
            if ["configure_program", "configure_room_program"].contains(type), try Self.object(reply)["ok"] as? Bool == true { native.configured = true }
            return reply
        }
    }

    /// A materialized schema-2 Core frame, encoded off the UI thread. The Rust
    /// catalogue owns source identities and global/transient reconciliation.
    func syncFrame(_ json: String, completion: @escaping Completion) {
        submit(json, limit: Self.frameBytes, completion: completion) { native in
            let catalogue = try native.sources(json)
            if catalogue["ok"] as? Bool != true {
                // A gap or unreadable frame must not tear down a player the
                // previous page already opened. Only the first failure, with
                // nothing accepted yet, clears the inventory.
                if let previous = native.inventory,
                   let slots = try Self.object(previous)["slots"] {
                    return try native.handleEvent(Self.encode(["type": "sources", "sources": slots]))
                }
                native.inventory = nil
                var reply = try Self.object(native.handleEvent("{\"type\":\"sources\",\"sources\":[]}"))
                reply["ok"] = false; reply["error"] = catalogue["error"] ?? "invalid_media_catalogue"
                return try Self.encode(reply)
            }
            let applied = try native.handleEvent(Self.encode(["type": "sources", "sources": catalogue["slots"] ?? []]))
            let accepted = try Self.object(applied)
            if accepted["ok"] as? Bool != true {
                native.inventory = nil
                // Core already removed the rejected inventory. Preserve those
                // commands so the native executor actually stops old players.
                return applied
            }
            native.inventory = try Self.encode(catalogue)
            return applied
        }
    }

    func control(key: String, instance: UInt64? = nil, json: String, completion: @escaping Completion) {
        submit(key + json, limit: Self.eventBytes, completion: completion) { native in
            guard native.configured else { throw MediaProgramBridgeError.notConfigured }
            let current = native.players.first { ($0["source"] as? [String: Any])?["key"] as? String == key }
            return try native.handleEvent(Self.encode([
                "type": "control", "key": key, "instance": instance.map { NSNumber(value: $0) } ?? current?["instance"] ?? 0,
                "control": Self.object(json),
            ]))
        }
    }
    func observe(_ json: String, completion: @escaping Completion) {
        internalEvent(json, allowed: ["observe"], completion: completion)
    }
    /// Worker framing of native player facts; never JSON encode on UIKit.
    func observe(_ value: [String:Any], completion: @escaping Completion) {
        submitValue(value, reserve:64 * 1024, allowed:["observe"], completion:completion)
    }
    /// Range outcome from this executor. Not a trusted classroom command.
    func reportFetch(_ value: [String:Any], completion: @escaping Completion) {
        submitValue(value, reserve:64 * 1024, allowed:["fetch_result"], completion:completion)
    }
    /// Warm upcoming media URLs through Core FetchBook without forcing playback.
    func prefetch(_ urls: [String], completion: @escaping Completion) {
        let trimmed = urls.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !trimmed.isEmpty else { return }
        submitValue(["type":"prefetch","urls":trimmed], reserve:64 * 1024, allowed:["prefetch"], completion:completion)
    }
    func control(key: String, instance: UInt64?, value: [String:Any], completion: @escaping Completion) {
        submit(bytes:64 * 1024, completion:completion) { native in
            guard native.configured else { throw MediaProgramBridgeError.notConfigured }
            let current = native.players.first { ($0["source"] as? [String:Any])?["key"] as? String == key }
            let json = try Self.encode(["type":"control","key":key,
                "instance":instance.map { NSNumber(value:$0) } ?? current?["instance"] ?? 0,"control":value])
            guard json.utf8.count <= 64 * 1024 else { throw MediaProgramBridgeError.overflow }
            return try native.handleEvent(json)
        }
    }
    func policy(_ value: [String:Any], completion: @escaping Completion) {
        submitValue(value,reserve:64 * 1024,allowed:["policy","set_policy","visibility"],completion:completion)
    }
    func probeAudioOutput(targetJSON: String, observations: [[String:Any]], completion: @escaping Completion) {
        submit(targetJSON,limit:Self.eventBytes,completion:completion) { native in
            let target = try Self.object(targetJSON)
            guard let type = target["type"] as? String, ["program_audio_output", "program_playback_output"].contains(type), let epoch = target["room_epoch"], let id = target["request_id"] else {
                throw MediaProgramBridgeError.invalidEvent
            }
            let field = type == "program_audio_output" ? "external_active" : "allowed"
            guard let value = target[field] as? Bool else { throw MediaProgramBridgeError.invalidEvent }
            let json = try Self.encode(["type":type + "_probe","room_epoch":epoch,"request_id":id,
                field:value,"observations":observations])
            guard json.utf8.count <= Self.eventBytes else { throw MediaProgramBridgeError.overflow }
            return try native.handleEvent(json)
        }
    }
    private func submitValue(_ value: [String:Any], reserve: Int, allowed: Set<String>, completion: @escaping Completion) {
        submit(bytes:reserve,completion:completion) { native in
            guard let type = value["type"] as? String, allowed.contains(type) else { throw MediaProgramBridgeError.invalidEvent }
            let json = try Self.encode(value)
            guard json.utf8.count <= reserve else { throw MediaProgramBridgeError.overflow }
            return try native.handleEvent(json)
        }
    }

    /// Only the native executor supplies fresh player properties. Not trusted public ingress.
    func probeAudioOutput(_ json: String, completion: @escaping Completion) {
        internalEvent(json, allowed: ["program_audio_output_probe", "program_playback_output_probe"], completion: completion)
    }
    func policy(_ json: String, completion: @escaping Completion) {
        internalEvent(json, allowed: ["policy", "set_policy", "visibility"], completion: completion)
    }
    private func internalEvent(_ json: String, allowed: Set<String>, completion: @escaping Completion) {
        submit(json, limit: Self.eventBytes, completion: completion) { native in
            guard let type = try Self.object(json)["type"] as? String, allowed.contains(type) else { throw MediaProgramBridgeError.invalidEvent }
            return try native.handleEvent(json)
        }
    }

    /// Cancels queued delivery. An already entered serial callback can finish.
    /// Completion runs on delivery after native worker teardown.
    func close(completion: @escaping () -> Void = {}) {
        lock.lock()
        let work = Array(pending.values); pending.removeAll(); pendingBytes = 0; closed = true
        lock.unlock()
        for item in work { delivery.async { item.completion(.failure(MediaProgramBridgeError.closed)) } }
        let native = native; let delivery = delivery
        worker.async { native.close(); delivery.async(execute: completion) }
    }
    private func submit(_ input: String, limit: Int, completion: @escaping Completion, action: @escaping (NativeState) throws -> String) {
        let bytes = input.utf8.count
        guard bytes <= limit else {
            delivery.async { completion(.failure(MediaProgramBridgeError.overflow)) }
            fail(MediaProgramBridgeError.overflow); return
        }
        submit(bytes:bytes,completion:completion,action:action)
    }
    private func submit(bytes: Int, completion: @escaping Completion, action: @escaping (NativeState) throws -> String) {
        let id = UUID()
        lock.lock()
        let error: MediaProgramBridgeError? = closed ? .closed : (pending.count >= 128 || pendingBytes + bytes > Self.frameBytes ? .overflow : nil)
        if error == nil { pending[id] = Pending(bytes: bytes, completion: completion); pendingBytes += bytes }
        lock.unlock()
        if let error {
            delivery.async { completion(.failure(error)) }
            if error == .overflow { fail(error) }
            return
        }
        worker.async { [self] in
            lock.lock(); let valid = pending[id] != nil && !closed; lock.unlock()
            guard valid else { return }
            var replyBytes = 0
            let result: Result<Reply, Error> = Result {
                let reply = try action(native)
                replyBytes = reply.utf8.count
                let parsed: [String: Any]
                do { parsed = try Self.object(reply) } catch { throw MediaProgramBridgeError.invalidReply }
                guard parsed["ok"] is Bool, parsed["commands"] is [[String: Any]], let players = parsed["players"] as? [[String: Any]] else { throw MediaProgramBridgeError.invalidReply }
                native.players = players
                return parsed
            }
            if case let .failure(error) = result,
               let failure = error as? MediaProgramBridgeError,
               failure == .invalidReply || failure == .unavailable {
                fail(error); return
            }
            if case .success = result {
                let bytes = replyBytes
                lock.lock()
                var overflow = false
                if var item = pending[id], !closed {
                    if bytes > Self.frameBytes || pendingBytes + bytes > Self.frameBytes {
                        overflow = true
                    } else {
                        item.bytes += bytes; pending[id] = item; pendingBytes += bytes
                    }
                }
                lock.unlock()
                if overflow { fail(MediaProgramBridgeError.overflow); return }
            }
            delivery.async { [self] in
                lock.lock(); let deliver = pending[id] != nil && !closed; lock.unlock()
                guard deliver else { return }
                if case let .success(reply) = result {
                    onReply(reply) { [self] executed in
                        delivery.async { [self] in
                            switch executed {
                            case .success: finishDelivery(id,result)
                            case .failure(let error): finishDelivery(id,.failure(error))
                            }
                        }
                    }
                } else { finishDelivery(id,result) }
            }
        }
    }
    private func finishDelivery(_ id: UUID, _ result: Result<Reply,Error>) {
        lock.lock()
        let item = closed ? nil : pending.removeValue(forKey:id)
        pendingBytes -= item?.bytes ?? 0
        lock.unlock()
        item?.completion(result)
    }
    private func fail(_ error: Error) {
        lock.lock(); let notify = !closed; lock.unlock()
        close()
        if notify { delivery.async { [onFatal] in onFatal(error) } }
    }
    private static func object(_ json: String) throws -> [String: Any] {
        guard let data = json.data(using: .utf8), let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw MediaProgramBridgeError.invalidEvent }
        return object
    }
    private static func encode(_ object: [String: Any]) throws -> String {
        guard JSONSerialization.isValidJSONObject(object) else { throw MediaProgramBridgeError.invalidEvent }
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }
}

/// Classroom playback decisions stay in the shared runtime. Player commands return on the main queue.
final class ClassroomMediaRuntime {
    private final class State {
        var handle: OpaquePointer?
        func close() {
            if let handle { mediaRuntimeDestroy(handle) }
            handle = nil
        }
        func handle(_ json: String) -> String? {
            if handle == nil { handle = mediaRuntimeCreate() }
            guard let handle, let raw = json.withCString({ mediaRuntimeHandle(handle, $0) }) else { return nil }
            defer { mediaStringFree(raw) }
            return String(cString: raw)
        }
    }
    private let state = State()
    private let queue = DispatchQueue(label: "io.drawskit.classroom-media")
    func close() {
        let state = state
        queue.async { state.close() }
    }
    func commands(_ json: String, completion: @escaping ([[String: Any]]) -> Void) {
        let state = state
        queue.async {
            let commands = Self.playbackCommands(state.handle(json))
            DispatchQueue.main.async { completion(commands) }
        }
    }
    private static func playbackCommands(_ json: String?) -> [[String: Any]] {
        guard let json, let data = json.data(using: .utf8),
              let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              reply["ok"] as? Bool == true,
              let commands = reply["commands"] as? [[String: Any]]
        else { return [] }
        return commands.filter { command in
            guard let type = command["type"] as? String else { return false }
            return type == "play" || type == "pause" || type == "seek"
        }
    }
}
