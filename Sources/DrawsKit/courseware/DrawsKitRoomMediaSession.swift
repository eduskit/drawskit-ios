import Foundation

/// Explicit local output instruction supplied by the owning SDK, not an OS grant.
public struct DrawsKitRoomPlaybackPermission {
    public let requestId: String
    public let allowed: Bool
    public init(requestId: String, allowed: Bool) { self.requestId = requestId; self.allowed = allowed }
    func validate(_ raw: Any, roomEpoch: String) throws {
        guard let reply = raw as? [String:Any], reply["ok"] as? Bool == true,
              let receipt = reply["playback_output"] as? [String:Any],
              receipt["room_epoch"] as? String == roomEpoch,
              receipt["request_id"] as? String == requestId,
              receipt["allowed"] as? Bool == allowed,
              receipt["applied"] as? Bool == true else {
            throw NativeRoomSessionDriver.error("media_initial_playback_not_applied")
        }
    }
}

/// Authenticated capabilities from the owning classroom SDK. Callbacks and
/// ownership checks run off main; no Room credentials or clock are synthesized.
public struct DrawsKitRoomMediaSessionOptions {
    public typealias Completion = (Result<Any,Error>) -> Void
    public let request: ([String:Any], @escaping Completion) -> (() -> Void)
    public let cleanupRequest: ([String:Any], @escaping Completion) -> (() -> Void)
    public let onRetired: () -> Void
    public let clockSample: () throws -> [String:Any]
    public let waitForClock: (@escaping Completion) -> (() -> Void)
    public let assertCurrent: () throws -> Void
    public let canControl: () throws -> Bool
    public let onReady: (Bool) -> Void
    public let onControlError: (Error) -> Void
    public let initialPlayback: DrawsKitRoomPlaybackPermission?
    public let supportsRate: Bool
    public init(request: @escaping ([String:Any], @escaping Completion) -> (() -> Void),
                cleanupRequest: @escaping ([String:Any], @escaping Completion) -> (() -> Void),
                onRetired: @escaping () -> Void,
                clockSample: @escaping () throws -> [String:Any],
                waitForClock: @escaping (@escaping Completion) -> (() -> Void),
                assertCurrent: @escaping () throws -> Void,
                canControl: @escaping () throws -> Bool,
                supportsRate: Bool, onReady: @escaping (Bool) -> Void, onControlError: @escaping (Error) -> Void = { _ in },
                initialPlayback: DrawsKitRoomPlaybackPermission? = nil) {
        self.initialPlayback = initialPlayback
        self.request = request; self.cleanupRequest=cleanupRequest;self.onRetired=onRetired; self.clockSample = clockSample; self.waitForClock = waitForClock
        self.assertCurrent = assertCurrent; self.canControl = canControl
        self.supportsRate = supportsRate; self.onReady = onReady; self.onControlError = onControlError
    }
}

/// The presentation scheduler serially calls step. Rust owns bootstrap, both
/// event tails and retirement; callers must await close before replacing scope.
public final class DrawsKitRoomMediaSession {
    public let sessionId: String
    private let driver: NativeRoomSessionDriver
    private let playback: (String, Bool, @escaping (Result<[String:Any],Error>) -> Void) -> Void
    init(sessionId: String, driver: NativeRoomSessionDriver,
         playback: @escaping (String, Bool, @escaping (Result<[String:Any],Error>) -> Void) -> Void) {
        self.sessionId = sessionId; self.driver = driver; self.playback = playback
    }
    /// Local hidden playback and output permission; completion contains the Core-verified receipt.
    public func setPlaybackAllowed(requestId: String, allowed: Bool,
        completion: @escaping (Result<[String:Any],Error>) -> Void) { playback(requestId, allowed, completion) }
    /// Host presentation tick; pass a full remote program delta when EduSDK delivered one.
    public func step(delta: [String: Any]? = nil,
        completion: @escaping (Result<[String:Any],Error>) -> Void) { driver.step(delta:delta, completion:completion) }
    public func close(completion: @escaping (Result<[String:Any],Error>) -> Void) { driver.close(completion:completion) }
}

/// Thread-safe OS ownership gate. This does not select any Core phase.
final class NativeRoomMediaLease {
    let id = UUID()
    private let lock = NSLock()
    private var accepting = true
    private var ready = false
    private var roomEpoch: String?
    private var controls: [UUID:NativeRoomEffectCancellation] = [:]
    var driver: NativeRoomSessionDriver?
    func check() throws {
        lock.lock(); let current = accepting; lock.unlock()
        if !current { throw NativeRoomSessionDriver.error("media_driver_cancelled") }
    }
    func quiesce() {
        lock.lock(); accepting = false; ready = false
        let pending = Array(controls.values); controls.removeAll(); lock.unlock()
        pending.forEach { $0.cancel() }
    }
    func beginControl() throws -> (UUID,NativeRoomEffectCancellation) {
        lock.lock(); defer { lock.unlock() }
        guard accepting, ready, controls.count < 32 else { throw NativeRoomSessionDriver.error("media_control_unavailable") }
        let id = UUID(), cancellation = NativeRoomEffectCancellation(); controls[id] = cancellation
        return (id,cancellation)
    }
    func endControl(_ id: UUID) { lock.lock(); controls.removeValue(forKey:id); lock.unlock() }
    func bindRoomEpoch(_ value: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard accepting, roomEpoch == nil || roomEpoch == value else { throw NativeRoomSessionDriver.error("media_session_epoch_changed") }
        roomEpoch = value
    }
    func playbackTarget(requestId: String, allowed: Bool) throws -> [String:Any] {
        lock.lock(); defer { lock.unlock() }
        guard accepting, let roomEpoch else { throw NativeRoomSessionDriver.error("media_session_not_open") }
        return ["type":"program_playback_output", "room_epoch":roomEpoch, "request_id":requestId, "allowed":allowed]
    }
    func setReady(_ value: Bool) { lock.lock(); ready = value && accepting; lock.unlock() }
    var isReady: Bool { lock.lock(); defer { lock.unlock() }; return accepting && ready }
}
