import Foundation

@_silgen_name("wb_engine_ordered_media_cut_json")
private func wb_engine_ordered_media_cut_json(_ handle: OpaquePointer?, _ input: UnsafePointer<CChar>?, _ length: Int) -> UnsafeMutablePointer<CChar>?
@_silgen_name("wb_engine_import_media_checkpoint_json")
private func wb_engine_import_media_checkpoint_json(_ handle: OpaquePointer?, _ bytes: UnsafePointer<UInt8>?, _ length: Int,
                                                     _ metadata: UnsafePointer<CChar>?, _ metadataLength: Int) -> UnsafeMutablePointer<CChar>?
@_silgen_name("wb_engine_free_string")
private func wb_engine_free_string(_ pointer: UnsafeMutablePointer<CChar>?)

/// I/O binding only. Caller holds the owning EngineSession lifetime lock.
/// Cursor, capture, checksum/gzip and playback-clock validation stay in Rust.
enum NativeMediaSessionPort {
    static func ordered(_ handle: OpaquePointer, json: String) -> String? {
        precondition(!Thread.isMainThread, "media_session_requires_worker")
        guard let pointer = json.withCString({ wb_engine_ordered_media_cut_json(handle, $0, json.utf8.count) }) else { return nil }
        defer { wb_engine_free_string(pointer) }
        return String(cString: pointer)
    }

    static func restore(_ handle: OpaquePointer, bytes: Data, metadata: String) -> String? {
        precondition(!Thread.isMainThread, "media_session_requires_worker")
        let pointer = bytes.withUnsafeBytes { buffer in
            metadata.withCString { encoded in
                wb_engine_import_media_checkpoint_json(handle, buffer.baseAddress?.assumingMemoryBound(to: UInt8.self),
                    buffer.count, encoded, metadata.utf8.count)
            }
        }
        guard let pointer else { return nil }
        defer { wb_engine_free_string(pointer) }
        return String(cString: pointer)
    }
}
