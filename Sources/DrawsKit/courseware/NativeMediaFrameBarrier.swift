import Foundation

/// A preceding native send synchronously enqueues its frame callback onto the
/// same worker. Consume that callback before enqueuing the UI publication fence.
/// The caller must already have awaited the document operation itself.
enum NativeMediaFrameBarrier {
    static func enqueue(worker: DispatchQueue, delivery: DispatchQueue, completion: @escaping () -> Void) {
        worker.async {
            worker.async { delivery.async(execute:completion) }
        }
    }
}
