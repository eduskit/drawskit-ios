import Foundation

/// Wire construction only; payload decoding and clock validation remain in Rust.
enum NativeMediaClockInput {
    static func observation(_ payload: String) throws -> String {
        precondition(!Thread.isMainThread, "media_clock_requires_worker")
        return try encode(["type": PlatformEventType.setMediaClockObservation, "payload_json": payload])
    }
    static func typed(server: UInt64, local: UInt64, displayed: UInt64?) throws -> String {
        precondition(!Thread.isMainThread, "media_clock_requires_worker")
        var event: [String: Any] = ["type": PlatformEventType.setMediaClock, "server_ms": server, "local_ms": local]
        if let displayed { event["displayed_ms"] = displayed }
        return try encode(event)
    }
    private static func encode(_ event: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self)
    }
}
