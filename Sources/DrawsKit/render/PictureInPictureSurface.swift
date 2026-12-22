import AVFoundation
import CoreImage
import UIKit

/// A second presentation of the room's immutable raster packets. Never moves
/// the input canvas, runs a document driver, or creates another player.
final class PictureInPictureSurface: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    private var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    private let queue = DispatchQueue(label: "io.drawskit.pip", qos: .userInitiated)
    private let compositor = PictureInPictureCompositor()
    private var timer: DispatchSourceTimer?
    private var inputs: [String: Video] = [:]
    private var packets: [CGImage] = []
    private var viewport = CGSize.zero
    private var busy = false
    private var pending = false
    private var generation: UInt64 = 0
    var onStop: (() -> Void)?
    var onVideoFrame: ((Bool) -> Void)?
    private var videoReady = false
    private var webSource: WebCoursewareFrames?
    private var webFrame: WebCoursewareFrames.Frame?

    func setWebSource(_ source: WebCoursewareFrames?) {
        guard webSource !== source else { return }
        webSource?.stop()
        webSource = source
        webFrame = nil
        generation &+= 1
        display.flushAndRemoveImage()
        source?.start { [weak self, weak source] frame in
            guard let self, let source, self.webSource === source else { return }
            self.webFrame = frame
            self.submit(force: true)
        }
    }

    private final class Video {
        let item: AVPlayerItem
        weak var player: AVPlayer?
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        var buffer: CVPixelBuffer?
        var rect: CGRect
        init(_ item: AVPlayerItem, player: AVPlayer, rect: CGRect) {
            self.player = player
            if #available(iOS 15, *) { player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible }
            self.item = item
            self.rect = rect
            item.add(output)
        }
        deinit {
            item.remove(output)
            if #available(iOS 15, *), player?.currentItem === item {
                player?.audiovisualBackgroundPlaybackPolicy = .automatic
            }
        }
    }

    func update(packets: [CGImage], viewport: CGSize, executor: MediaProgramPlayerExecutor?) {
        guard onStop != nil else { return }
        self.packets = packets
        self.viewport = viewport
        var next = [String: Video]()
        for state in executor?.states ?? [] {
            guard let source = state["source"] as? [String: Any],
                  source["kind"] as? String == MediaDefaults.kindVideo,
                  let key = source["key"] as? String,
                  let player = executor?.player(for: key), let item = player.currentItem,
                  let raw = source["rect"] as? [String: Any] else { continue }
            let rect = CGRect(x: (raw["x"] as? NSNumber)?.doubleValue ?? 0,
                              y: (raw["y"] as? NSNumber)?.doubleValue ?? 0,
                              width: (raw["width"] as? NSNumber)?.doubleValue ?? 0,
                              height: (raw["height"] as? NSNumber)?.doubleValue ?? 0)
            guard !rect.isEmpty else { continue }
            if let existing = inputs[key], existing.item === item {
                existing.rect = rect
                next[key] = existing
            } else {
                next[key] = Video(item, player: player, rect: rect)
            }
        }
        if next.count != inputs.count || next.contains(where: { inputs[$0.key] !== $0.value }) {
            generation &+= 1
        }
        inputs = next
        if inputs.isEmpty {
            timer?.cancel()
            timer = nil
        } else if timer == nil {
            let clock = DispatchSource.makeTimerSource(queue: .main)
            clock.schedule(deadline: .now(), repeating: .milliseconds(50), leeway: .milliseconds(5))
            clock.setEventHandler { [weak self] in self?.submit(force: false) }
            timer = clock
            clock.resume()
        }
        submit(force: true)
    }

    // One frame in flight, one dirty bit. A slow decoder or display never
    // backpressures Room receipts, touch delivery or the main renderer.
    private func submit(force: Bool) {
        guard !packets.isEmpty, viewport.width > 0, viewport.height > 0 else { return }
        guard webSource == nil || webFrame != nil else { return }
        if busy { pending = pending || force; return }
        var changed = force
        var planes: [(CGRect, CVPixelBuffer)] = []
        for input in inputs.values {
            let time = input.output.itemTime(forHostTime: CACurrentMediaTime())
            if input.output.hasNewPixelBuffer(forItemTime: time),
               let frame = input.output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
                input.buffer = frame
                changed = true
            }
            if let frame = input.buffer { planes.append((input.rect, frame)) }
        }
        if videoReady != !planes.isEmpty {
            videoReady = !planes.isEmpty
            onVideoFrame?(videoReady)
        }
        guard changed else { return }
        busy = true
        let videos = planes
        let token = generation
        queue.async { [weak self, packets, viewport, compositor, webFrame] in
            let sample = autoreleasepool { compositor.makeSample(packets, videos, viewport, webFrame: webFrame) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.onStop != nil else { return }
                self.busy = false
                if let sample, token == self.generation {
                    if self.display.status == .failed { self.display.flush() }
                    if self.display.isReadyForMoreMediaData { self.display.enqueue(sample) }
                }
                if self.pending {
                    self.pending = false
                    self.submit(force: true)
                }
            }
        }
    }

    override func willMove(toSuperview newSuperview: UIView?) {
        if newSuperview == nil { stop() }
        super.willMove(toSuperview: newSuperview)
    }

    // Clear stale content during a page transition without moving the input
    // board or acknowledging a media command on behalf of the executor.
    func clearFrames() {
        generation &+= 1
        pending = false
        timer?.cancel()
        timer = nil
        webSource?.stop()
        webSource = nil
        webFrame = nil
        inputs.removeAll()
        packets.removeAll()
        display.flushAndRemoveImage()
    }

    func stop() {
        clearFrames()
        let callback = onStop
        onStop = nil
        callback?()
    }
}

/// Worker-confined. The committed packet already has transparent native video
/// slots and all permanent annotations. The transient ink packet goes last.
final class PictureInPictureCompositor {
    static let maxDimension: CGFloat = 960
    private lazy var ci = CIContext(options: [.useSoftwareRenderer: true])
    private var pool: CVPixelBufferPool?
    private var size = CGSize.zero

    func makeSample(_ packets: [CGImage], _ videos: [(CGRect, CVPixelBuffer)],
                    _ viewport: CGSize, webFrame: WebCoursewareFrames.Frame? = nil) -> CMSampleBuffer? {
        guard let first = packets.first, viewport.width > 0, viewport.height > 0 else { return nil }
        let scale = min(1, Self.maxDimension / CGFloat(max(first.width, first.height)))
        let width = max(2, Int(CGFloat(first.width) * scale) & ~1)
        let height = max(2, Int(CGFloat(first.height) * scale) & ~1)
        let extent = CGRect(x: 0, y: 0, width: width, height: height)
        if size != extent.size || pool == nil {
            size = extent.size
            let attrs: [String: Any] = [kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        }
        var buffer: CVPixelBuffer?
        let limit = [kCVPixelBufferPoolAllocationThresholdKey as String: 3]
        guard let pool, CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool,
                limit as CFDictionary, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return nil }
        do {
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width,
                height: height, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                    CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(extent)
            if let webFrame {
                let rect = webFrame.placement
                context.draw(webFrame.image, in: CGRect(x: rect.minX * size.width,
                    y: (1 - rect.maxY) * size.height, width: rect.width * size.width, height: rect.height * size.height))
            }
            for (slot, frame) in videos {
                let source = CIImage(cvPixelBuffer: frame)
                guard let image = ci.createCGImage(source, from: source.extent) else { continue }
                var rect = MediaSurfacePlacement.viewRect(viewport: viewport, view: size, source: slot)
                rect.origin.y = size.height - rect.maxY
                context.draw(image, in: AVMakeRect(aspectRatio: source.extent.size, insideRect: rect))
            }
            for packet in packets {
                context.draw(packet, in: AVMakeRect(aspectRatio: CGSize(width: packet.width, height: packet.height),
                                                    insideRect: extent))
            }
        }
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer,
            formatDescriptionOut: &format) == noErr, let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer,
            formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
            let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        return sample
    }
}
