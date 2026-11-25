import UIKit
import AVFoundation

/// UIKit projection of the executor's immutable Core snapshots. No local
/// timeline or optimistic classroom transport state is maintained here.
final class MediaProgramPlayerHost {
    private final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        var readyObservation: NSKeyValueObservation?
    }
    private final class Overlay: UIView {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            let result = super.hitTest(point, with: event)
            return result === self ? nil : result
        }
    }
    private final class Controls: UIView {
        let play = UIButton(type: .system), mute = UIButton(type: .system), draw = UIButton(type: .system)
        let seek = UISlider(), volume = UISlider()
        var state: [String: Any] = [:]
        var personal: [String: Any] = [:]
        var send: (([String: Any]) -> Void)?
        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = UIColor.black.withAlphaComponent(0.8); layer.cornerRadius = 6; clipsToBounds = true
            for button in [play, mute, draw] { button.tintColor = .white; addSubview(button) }
            addSubview(seek); addSubview(volume); volume.minimumValue = 0; volume.maximumValue = 100
            play.accessibilityIdentifier = "drawskitMediaPlay"; seek.accessibilityIdentifier = "drawskitMediaSeek"
            mute.accessibilityIdentifier = "drawskitMediaMute"; volume.accessibilityIdentifier = "drawskitMediaVolume"
            draw.accessibilityIdentifier = "drawskitMediaDraw"
            play.addTarget(self, action: #selector(playPressed), for: .touchUpInside)
            mute.addTarget(self, action: #selector(mutePressed), for: .touchUpInside)
            draw.addTarget(self, action: #selector(drawPressed), for: .touchUpInside)
            seek.addTarget(self, action: #selector(seekChanged), for: [.touchUpInside, .touchUpOutside])
            volume.addTarget(self, action: #selector(volumeChanged), for: [.touchUpInside, .touchUpOutside])
            seek.addTarget(self, action: #selector(cancelSliders), for: .touchCancel)
            volume.addTarget(self, action: #selector(cancelSliders), for: .touchCancel)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
        override func layoutSubviews() {
            super.layoutSubviews()
            let w = bounds.width
            play.frame = CGRect(x: 2,y: 2,width: 48,height: 32)
            draw.frame = CGRect(x: max(50,w-152),y: 2,width: 48,height: 32)
            mute.frame = CGRect(x: max(50,w-102),y: 2,width: 42,height: 32)
            volume.frame = CGRect(x: max(92,w-60),y: 2,width: 56,height: 32)
            seek.frame = CGRect(x: 54,y: 2,width: max(0,w-210),height: 32)
            seek.isHidden = w < 270; volume.isHidden = w < 190; draw.isHidden = w < 240 || (state["source"] as? [String: Any])?["kind"] as? String != "video"
        }
        func update(_ state: [String: Any], personal: [String: Any]) {
            self.state = state; self.personal = personal
            let status = state["status"] as? String ?? "loading"
            let canControl = state["can_control"] as? Bool ?? false
            let bound = personal["desired"] is [String: Any]
            mute.isEnabled = !personal.isEmpty; volume.isEnabled = !personal.isEmpty
            play.setTitle(status == "error" ? "Retry" : status == "ended" ? "Replay" : status == "playing" ? "Pause" : "Play", for: .normal)
            play.isEnabled = status == "error" || (canControl && bound && status != "loading")
            mute.setTitle((personal["local_muted"] as? Bool ?? state["muted"] as? Bool ?? false) ? "Unmute" : "Mute", for: .normal)
            draw.setTitle(state["video_draw_enabled"] as? Bool == true ? "Watch" : "Draw", for: .normal)
            draw.isEnabled = canControl && bound
            if !volume.isTracking { volume.value = (personal["local_volume"] as? NSNumber ?? state["volume"] as? NSNumber)?.floatValue ?? 100 }
            seek.isEnabled = canControl && bound && state["seekable"] as? Bool == true
            if !seek.isTracking {
                let duration = (state["duration_ms"] as? NSNumber)?.doubleValue ?? 0
                seek.value = duration > 0 ? Float(((state["position_ms"] as? NSNumber)?.doubleValue ?? 0) / duration) : 0
            }
            setNeedsLayout()
        }
        @objc private func playPressed() { send?(["action": state["status"] as? String == "error" ? "retry" : state["status"] as? String == "ended" ? "replay" : state["status"] as? String == "playing" ? "pause" : "play"]) }
        @objc private func mutePressed() { send?(["action":"mute","muted":!(personal["local_muted"] as? Bool ?? state["muted"] as? Bool ?? false)]) }
        @objc private func drawPressed() { send?(["action":"video_draw","enabled":!(state["video_draw_enabled"] as? Bool ?? false)]) }
        @objc private func seekChanged() { send?(["action":"seek","position_ms":Int(((state["duration_ms"] as? NSNumber)?.doubleValue ?? 0) * Double(seek.value))]) }
        @objc private func volumeChanged() { send?(["action":"volume","volume":Int(volume.value.rounded())]) }
        @objc private func cancelSliders() {
            let duration = (state["duration_ms"] as? NSNumber)?.doubleValue ?? 0
            seek.value = duration > 0 ? Float(((state["position_ms"] as? NSNumber)?.doubleValue ?? 0)/duration) : 0
            volume.value = (personal["local_volume"] as? NSNumber ?? state["volume"] as? NSNumber)?.floatValue ?? 100
        }
    }
    let executor: MediaProgramPlayerExecutor
    /// Logical size of the bitmap on screen. Layout uses this, not a second viewport.
    private var displayedViewport = CGSize.zero
    private weak var view: DrawsKitView?
    private let root: UIView
    private let underlay = UIView()
    private let overlay = Overlay()
    private let audioDock = UIScrollView()
    private var surfaces: [String: Surface] = [:]
    private var bars: [String: Controls] = [:]
    private var shields: [String: UIButton] = [:]
    private var viewport = CGSize.zero
    private var waitingForSources = true
    private var appActive = UIApplication.shared.applicationState == .active
    private var attachmentGeneration: UInt64 = 0
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var stopped = false
    private var renderQueued = false
    var onNeedsFreshFrame: (() -> Void)?
    /// True only after AVPlayerLayer has a picture. The page image stays until then.
    var onVideoPresented: ((Bool) -> Void)?
    private var videoExposed = false
    var surfaceReady: Bool { appActive && !waitingForSources && !stopped && !executor.closed }

    init(root: UIView, view: DrawsKitView, executor: MediaProgramPlayerExecutor) {
        precondition(Thread.isMainThread && root !== view && view.isDescendant(of: root))
        self.root = root; self.view = view; self.executor = executor
        underlay.isUserInteractionEnabled = false
        var sibling: UIView = view
        while let parent = sibling.superview, parent !== root { sibling = parent }
        root.insertSubview(underlay, belowSubview: sibling); root.addSubview(overlay)
        overlay.addSubview(audioDock); audioDock.alwaysBounceVertical = true
        for layer in [underlay, overlay] { layer.frame = root.bounds; layer.autoresizingMask = [.flexibleWidth,.flexibleHeight] }
        executor.setSurfaceVisible(false)
        lifecycleObservers.append(NotificationCenter.default.addObserver(forName:UIApplication.willResignActiveNotification,object:nil,queue:.main) { [weak self] _ in
            guard let self, !self.stopped else { return }
            self.appActive = false; self.attachmentGeneration &+= 1; self.waitingForSources = true
            self.executor.setSurfaceVisible(false)
        })
        lifecycleObservers.append(NotificationCenter.default.addObserver(forName:UIApplication.didBecomeActiveNotification,object:nil,queue:.main) { [weak self] _ in
            guard let self, !self.stopped else { return }
            self.appActive = true; self.attachmentGeneration &+= 1; self.waitingForSources = true
            self.onNeedsFreshFrame?()
        })
    }
    /// Completes after inventory, native commands and layer attachment. This is
    /// a UI handoff barrier, not proof that the GPU has displayed a frame.
    func sync(frame: [String: Any], json: String, completion: MediaProgramBridge.Completion? = nil) {
        precondition(Thread.isMainThread)
        guard !stopped, appActive else { completion?(.failure(MediaProgramBridgeError.closed)); return }
        let viewport = frame["viewport"] as? [String: Any] ?? [:]
        self.viewport = CGSize(width: (viewport["width"] as? NSNumber)?.doubleValue ?? 0, height: (viewport["height"] as? NSNumber)?.doubleValue ?? 0)
        let generation = attachmentGeneration
        executor.syncFrame(json) { [weak self] result in
            guard let self, !self.stopped, self.appActive, self.attachmentGeneration == generation else {
                completion?(.failure(MediaProgramBridgeError.closed)); return
            }
            guard case let .success(reply) = result, reply["ok"] as? Bool == true else { completion?(result); return }
            let finish: MediaProgramBridge.Completion = { [weak self] visibility in
                guard let self, !self.stopped, self.appActive, self.attachmentGeneration == generation else {
                    completion?(.failure(MediaProgramBridgeError.closed)); return
                }
                guard case let .success(policy) = visibility, policy["ok"] as? Bool == true else { completion?(visibility); return }
                self.waitingForSources = false
                self.render()
                completion?(.success(reply))
            }
            if self.waitingForSources { self.executor.setSurfaceVisible(true, completion: finish) }
            else { self.render(); completion?(.success(reply)) }
        }
    }
    func volume(_ key: String) -> Int {
        (executor.programs.first { $0["key"] as? String == key }?["local_volume"] as? NSNumber)?.intValue ?? 100
    }
    func destroy() {
        guard !stopped else { return }; stopped = true
        attachmentGeneration &+= 1
        lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }; lifecycleObservers.removeAll()
        executor.setSurfaceVisible(false); surfaces.values.forEach { $0.playerLayer.player = nil }
        underlay.removeFromSuperview(); overlay.removeFromSuperview(); view?.setNativeMediaActive(false)
        if videoExposed { videoExposed = false; onVideoPresented?(false) }
        surfaces.removeAll(); bars.removeAll(); shields.removeAll()
    }
    func refresh() {
        guard !stopped, !renderQueued else { return }; renderQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.stopped else { return }; self.renderQueued = false
            if !self.waitingForSources { self.render() }
        }
    }
    private func render() {
        let keep = Set(executor.states.compactMap { ($0["source"] as? [String: Any])?["key"] as? String })
        for key in Set(surfaces.keys).union(bars.keys).union(shields.keys) where !keep.contains(key) {
            surfaces.removeValue(forKey:key)?.removeFromSuperview(); bars.removeValue(forKey:key)?.removeFromSuperview(); shields.removeValue(forKey:key)?.removeFromSuperview()
        }
        let preferences = Dictionary(uniqueKeysWithValues: executor.programs.compactMap { program -> (String,[String: Any])? in
            guard let key = program["key"] as? String else { return nil }; return (key,program)
        })
        for state in executor.states {
            guard let source = state["source"] as? [String: Any], let key = source["key"] as? String else { continue }
            if source["kind"] as? String == "video" {
                let surface = surfaces[key] ?? Surface(); surfaces[key] = surface
                if surface.superview == nil { underlay.addSubview(surface) }
                surface.backgroundColor = .clear
                surface.playerLayer.player = executor.player(for:key); surface.playerLayer.videoGravity = .resizeAspect
                if surface.readyObservation == nil {
                    surface.readyObservation = surface.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] _, _ in
                        DispatchQueue.main.async { self?.publishVideoExposure() }
                    }
                }
            }
            let bar = bars[key] ?? Controls(); bars[key] = bar
            let docked = source["rect"] == nil || source["rect"] is NSNull || source["global"] as? Bool == true
            let parent: UIView = docked ? audioDock : overlay
            if bar.superview !== parent { parent.addSubview(bar) }
            bar.update(state, personal: preferences[key] ?? [:])
            bar.send = { [weak self, weak bar] action in
                guard let self, let instance = (bar?.state["instance"] as? NSNumber)?.uint64Value else { return }
                self.executor.control(key:key, instance:instance, action:action)
            }
            bar.isHidden = state["controls"] as? Bool != true
            if source["kind"] as? String == "video", state["video_draw_enabled"] as? Bool != true {
                let shield = shields[key] ?? UIButton(type:.custom); shields[key] = shield
                if shield.superview == nil { overlay.insertSubview(shield,at:0) }
            } else { shields.removeValue(forKey:key)?.removeFromSuperview() }
        }
        publishVideoExposure()
        layout()
    }
    /// Keep the courseware picture in the slot until a decoded frame is behind it.
    private func publishVideoExposure() {
        guard !stopped else { return }
        let ready = surfaces.values.contains { $0.playerLayer.isReadyForDisplay && $0.playerLayer.player?.currentItem != nil }
        let exposed = ready || (videoExposed && surfaces.values.contains { $0.playerLayer.player?.currentItem != nil })
        view?.setNativeMediaActive(exposed)
        guard exposed != videoExposed else { return }
        videoExposed = exposed
        onVideoPresented?(exposed)
    }
    func noteDisplayedViewport(_ size: CGSize) {
        precondition(Thread.isMainThread)
        guard !stopped, size.width > 0, size.height > 0, size != displayedViewport else { return }
        displayedViewport = size
        layout()
    }
    func layout() {
        guard !stopped, let view else { return }
        let placedViewport = displayedViewport.width > 0 && displayedViewport.height > 0
            ? displayedViewport
            : viewport
        guard placedViewport.width > 0, placedViewport.height > 0,
              view.bounds.width > 0, view.bounds.height > 0 else { return }
        let dockCount = executor.states.filter { state in
            let source = state["source"] as? [String: Any] ?? [:]
            return (source["rect"] == nil || source["rect"] is NSNull || source["global"] as? Bool == true) && state["controls"] as? Bool == true
        }.count
        let dockHeight = min(CGFloat(dockCount)*38, root.bounds.height*0.35)
        audioDock.frame = CGRect(x:8,y:max(0,root.bounds.height-root.safeAreaInsets.bottom-dockHeight),width:max(0,root.bounds.width-16),height:dockHeight)
        audioDock.contentSize = CGSize(width:audioDock.bounds.width,height:CGFloat(dockCount)*38)
        audioDock.isHidden = dockCount == 0
        var dock = CGFloat.zero
        for state in executor.states {
            guard let source = state["source"] as? [String: Any], let key = source["key"] as? String else { continue }
            let rect: CGRect?
            if let raw = source["rect"] as? [String: Any] {
                let slot = CGRect(
                    x: (raw["x"] as? NSNumber)?.doubleValue ?? 0,
                    y: (raw["y"] as? NSNumber)?.doubleValue ?? 0,
                    width: (raw["width"] as? NSNumber)?.doubleValue ?? 0,
                    height: (raw["height"] as? NSNumber)?.doubleValue ?? 0
                )
                let placed = MediaSurfacePlacement.viewRect(
                    viewport: placedViewport,
                    view: view.bounds.size,
                    source: slot
                )
                rect = view.convert(placed, to: overlay)
            } else { rect = nil }
            surfaces[key]?.frame = rect ?? .zero; shields[key]?.frame = rect ?? .zero
            if let rect, source["global"] as? Bool != true {
                bars[key]?.frame = CGRect(x:rect.minX,y:max(rect.minY,rect.maxY-36),width:rect.width,height:36)
            } else {
                bars[key]?.frame = CGRect(x:0,y:dock,width:audioDock.bounds.width,height:36)
                if state["controls"] as? Bool == true { dock += 38 }
            }
        }
    }
}
