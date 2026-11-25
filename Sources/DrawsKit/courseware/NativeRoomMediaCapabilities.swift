import Foundation
import CoreFoundation

/// Concrete native effects for the shared Rust driver. No phase, cursor, retry
/// or clock planning lives here; every call is selected by Core.
final class NativeRoomMediaCapabilities {
    typealias Reply = [String:Any]
    typealias Completion = (Result<Any,Error>) -> Void
    struct Ports {
        let stop: (@escaping Completion) -> Void
        let claim: (@escaping Completion) -> Void
        let request: (Reply, @escaping Completion) -> (() -> Void)
        let cleanupRequest: (Reply, @escaping Completion) -> (() -> Void)
        let clock: () throws -> Reply
        let waitClock: (@escaping Completion) -> (() -> Void)
        let canControl: () throws -> Bool
        let open: (Reply, @escaping Completion) -> Void
        let apply: (Reply, @escaping Completion) -> Void
        let handoff: (@escaping Completion) -> Void
        let applied: (UInt64, @escaping Completion) -> Void
    }
    private let ports: Ports
    private let delayQueue = DispatchQueue(label:"io.drawskit.room-effect-delay",qos:.userInitiated)
    init(ports: Ports) { self.ports = ports }
    func execute(_ effect: Reply, cancellation: NativeRoomEffectCancellation, cleanup: Bool, completion: @escaping Completion) {
        precondition(!Thread.isMainThread,"media_effect_requires_worker")
        do {
            if !cleanup { try cancellation.check() }
            let payload = effect["payload"] as? Reply ?? [:]
            switch effect["kind"] as? String {
            case "stop_media": ports.stop(completion)
            case "claim_documents": ports.claim(completion)
            case "request": cancellation.install(cleanup ? ports.cleanupRequest(payload,completion) : ports.request(payload,completion))
            case "clock": completion(.success(try ports.clock()))
            case "wait_clock": cancellation.install(ports.waitClock(completion))
            case "wait_outbox":
                guard let delay = payload["delay_ms"] as? Int, delay >= 0, delay <= 20_000 else {
                    throw NativeRoomSessionDriver.error("invalid_media_driver_delay")
                }
                let timer = DispatchSource.makeTimerSource(queue:delayQueue)
                timer.setEventHandler { timer.setEventHandler {}; timer.cancel(); completion(.success(NSNull())) }
                timer.schedule(deadline:.now() + .milliseconds(delay)); timer.resume()
                cancellation.install { timer.setEventHandler {}; timer.cancel() }
            case "control_policy": completion(.success(try ports.canControl()))
            case "open_media": ports.open(payload,completion)
            case "apply_media":
                ports.apply(payload) { [ports] result in
                    guard case let .success(value) = result else { completion(result); return }
                    guard (value as? Reply)?["ok"] as? Bool == true else { completion(result); return }
                    // Preparing/confirming a Room projection must include actual
                    // inventory and OS commands before Core advances its ACK.
                    let type = payload["type"] as? String
                    if ["configure_room_program","room_program","program","presentation_time"].contains(type ?? "") {
                        ports.handoff { handoff in
                            do { try Self.checkHandoff(handoff); completion(result) }
                            catch { completion(.failure(error)) }
                        }
                    } else { completion(result) }
                }
            case "documents_applied":
                guard let number = payload["doc_seq"] as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID(),
                      let seq = UInt64(number.stringValue) else {
                    throw NativeRoomSessionDriver.error("invalid_media_document_cursor")
                }
                ports.handoff { [ports] result in
                    do { try Self.checkHandoff(result); ports.applied(seq,completion) }
                    catch { completion(.failure(error)) }
                }
            default: throw NativeRoomSessionDriver.error("unsupported_media_driver_effect")
            }
        } catch { completion(.failure(error)) }
    }
    private static func checkHandoff(_ result: Result<Any,Error>) throws {
        let value = try result.get()
        guard (value as? Reply)?["ok"] as? Bool == true else {
            throw NativeRoomSessionDriver.error("media_frame_handoff_rejected")
        }
    }

}
