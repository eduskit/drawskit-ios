import UIKit
import WebKit

/// Use the same page, JS state and viewport as the inline board. No second
/// navigation, bridge, audio track or WebKit work while PiP is only prepared.
final class WebCoursewareFrames {
    struct Frame {
        let image: CGImage
        let placement: CGRect // normalized top-left coordinates in the board
    }

    typealias Read = (@escaping (Frame?) -> Void) -> Void
    private let read: Read
    private let deadline: DispatchTimeInterval
    private let interval = DispatchTimeInterval.milliseconds(200)
    private var beginReading: (() -> Void)?
    private var endReading: (() -> Void)?
    private var receive: ((Frame) -> Void)?
    private var ticket: DispatchWorkItem?
    var onFailure: (() -> Void)?

    init(deadline: DispatchTimeInterval = .seconds(3), read: @escaping Read) {
        self.deadline = deadline
        self.read = read
    }

    convenience init(webView: WKWebView, container: UIView, board: UIView) {
        self.init { [weak webView, weak container, weak board] done in
            guard let webView, let board, let container, !container.bounds.isEmpty, !board.bounds.isEmpty else {
                done(nil)
                return
            }
            if webView.bounds.size != container.bounds.size { webView.frame = container.bounds }
            let rect = container.convert(container.bounds, to: board)
            let placement = CGRect(x: (rect.minX - board.bounds.minX) / board.bounds.width,
                                   y: (rect.minY - board.bounds.minY) / board.bounds.height,
                                   width: rect.width / board.bounds.width, height: rect.height / board.bounds.height)
            let config = WKSnapshotConfiguration()
            config.rect = webView.bounds
            let length = max(webView.bounds.width, webView.bounds.height)
            let scale = min(1, PictureInPictureCompositor.maxDimension / (length * webView.traitCollection.displayScale))
            config.snapshotWidth = NSNumber(value: Double(webView.bounds.width * scale))
            config.afterScreenUpdates = false
            webView.takeSnapshot(with: config) { image, error in
                guard error == nil, let image = image?.cgImage else { done(nil); return }
                done(Frame(image: image, placement: placement))
            }
        }
        // The background UIWindow can return an all-transparent compositor
        // snapshot. Use WebKit's offscreen path for this same page, retaining
        // its bridge and JS state. Keep the transformed placeholder on board.
        beginReading = { [weak webView, weak container] in
            guard let webView, let container, webView.superview === container else { return }
            webView.removeFromSuperview()
        }
        endReading = { [weak webView, weak container] in
            guard let webView, let container, webView.superview == nil else { return }
            webView.frame = container.bounds
            container.addSubview(webView)
        }
    }

    func start(_ receive: @escaping (Frame) -> Void) {
        stop()
        self.receive = receive
        beginReading?()
        request()
    }

    func stop() {
        ticket?.cancel()
        ticket = nil
        if receive != nil { endReading?() }
        receive = nil
    }

    // Only one request outstanding. A stalled WebKit process must not leave a
    // static lesson on screen. Late completions cannot publish to a new owner.
    private func request() {
        let timeout = DispatchWorkItem { [weak self] in self?.fail() }
        ticket = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + deadline, execute: timeout)
        read { [weak self, weak timeout] frame in
            guard let self, let timeout, self.ticket === timeout, !timeout.isCancelled else { return }
            timeout.cancel()
            guard let frame else { self.fail(); return }
            let next = DispatchWorkItem { [weak self] in self?.request() }
            self.ticket = next
            DispatchQueue.main.asyncAfter(deadline: .now() + self.interval, execute: next)
            self.receive?(frame)
        }
    }

    private func fail() {
        stop()
        onFailure?()
    }
}
