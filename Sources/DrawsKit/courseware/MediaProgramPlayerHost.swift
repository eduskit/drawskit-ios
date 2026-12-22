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
        let play = UIButton(type: .system)
        let mute = UIButton(type: .system)
        let seek = UISlider()
        var state: [String: Any] = [:]
        var docked = false
        var send: (([String: Any]) -> Void)?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            clipsToBounds = true
            for button in [play, mute] {
                button.tintColor = .white
                button.backgroundColor = MediaDefaults.controlScrimColor
                button.layer.borderWidth = MediaDefaults.controlButtonBorderWidth
                button.layer.borderColor = UIColor.white.withAlphaComponent(MediaDefaults.controlButtonBorderAlpha).cgColor
                button.clipsToBounds = true
                addSubview(button)
            }
            seek.minimumValue = 0
            seek.maximumValue = 1
            seek.minimumTrackTintColor = .white
            seek.maximumTrackTintColor = UIColor.white.withAlphaComponent(MediaDefaults.controlButtonBorderAlpha)
            seek.thumbTintColor = .white
            addSubview(seek)
            play.accessibilityIdentifier = "drawskitMediaPlay"
            mute.accessibilityIdentifier = "drawskitMediaMute"
            seek.accessibilityIdentifier = "drawskitMediaSeek"
            seek.accessibilityLabel = "播放进度"
            play.addTarget(self, action: #selector(playPressed), for: .touchUpInside)
            mute.addTarget(self, action: #selector(mutePressed), for: .touchUpInside)
            seek.addTarget(self, action: #selector(seekChanged), for: [.touchUpInside, .touchUpOutside])
            seek.addTarget(self, action: #selector(cancelSliders), for: .touchCancel)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            let result = super.hitTest(point, with: event)
            return result === self && !docked ? nil : result
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let w = bounds.width
            let h = bounds.height
            let seekHeight = min(MediaDefaults.controlSeekHeight, h)
            seek.frame = CGRect(x: 0, y: max(0, h - seekHeight), width: w, height: seekHeight)
            if docked {
                backgroundColor = MediaDefaults.controlDockColor
                layer.cornerRadius = MediaDefaults.controlDockCornerRadius
                let buttonSize = MediaDefaults.controlDockButtonSize
                let inset = MediaDefaults.controlDockButtonInset
                play.frame = CGRect(x: (w - buttonSize) * 0.5, y: inset, width: buttonSize, height: buttonSize)
                mute.frame = CGRect(x: max(0, w - buttonSize - inset), y: inset, width: buttonSize, height: buttonSize)
            } else {
                backgroundColor = .clear
                layer.cornerRadius = 0
                let playSize = MediaDefaults.controlPlayButtonSize
                let muteSize = MediaDefaults.controlMuteButtonSize
                let muteInset = MediaDefaults.controlMuteInset
                play.frame = CGRect(x: (w - playSize) * 0.5, y: (h - playSize) * 0.5, width: playSize, height: playSize)
                mute.frame = CGRect(x: max(0, w - muteSize - muteInset), y: muteInset, width: muteSize, height: muteSize)
            }
            play.layer.cornerRadius = play.bounds.height * 0.5
            mute.layer.cornerRadius = mute.bounds.height * 0.5
        }

        func update(_ state: [String: Any], docked: Bool) {
            self.state = state
            self.docked = docked
            let status = state["status"] as? String ?? "loading"
            let canControl = state["can_control"] as? Bool ?? false
            let playing = status == "playing"
            let muted = state["muted"] as? Bool ?? false
            let playConfig = UIImage.SymbolConfiguration(pointSize: MediaDefaults.controlPlaySymbolSize, weight: .semibold)
            let muteConfig = UIImage.SymbolConfiguration(pointSize: MediaDefaults.controlMuteSymbolSize, weight: .semibold)
            play.setImage(UIImage(systemName: playing ? "pause.fill" : "play.fill", withConfiguration: playConfig), for: .normal)
            play.accessibilityLabel = playing ? "暂停" : "播放"
            play.isEnabled = canControl
            mute.setImage(UIImage(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill", withConfiguration: muteConfig), for: .normal)
            mute.accessibilityLabel = muted ? "取消静音" : "静音"
            mute.isEnabled = canControl
            let duration = (state["duration_ms"] as? NSNumber)?.doubleValue ?? 0
            seek.isEnabled = canControl && (state["seekable"] as? Bool == true) && duration > 0
            if !seek.isTracking {
                seek.value = duration > 0 ? Float(((state["position_ms"] as? NSNumber)?.doubleValue ?? 0) / duration) : 0
            }
            setNeedsLayout()
        }

        @objc private func playPressed() {
            let status = state["status"] as? String ?? "loading"
            let action = status == "error" ? MediaDefaults.actionRetry
                : status == "playing" ? MediaDefaults.syncActionPause
                : MediaDefaults.syncActionPlay
            send?(["action": action])
        }

        @objc private func mutePressed() {
            let muted = state["muted"] as? Bool ?? false
            send?(["action": MediaDefaults.actionMute, "muted": !muted])
        }

        @objc private func seekChanged() {
            let duration = (state["duration_ms"] as? NSNumber)?.doubleValue ?? 0
            send?(["action": MediaDefaults.syncActionSeek, "position_ms": Int(duration * Double(seek.value))])
        }

        @objc private func cancelSliders() {
            let duration = (state["duration_ms"] as? NSNumber)?.doubleValue ?? 0
            seek.value = duration > 0 ? Float(((state["position_ms"] as? NSNumber)?.doubleValue ?? 0) / duration) : 0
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
    private var pipVisible = false
    private var pipVideoReady = false

    func pictureInPictureVisible(_ visible: Bool) {
        guard !stopped, visible != pipVisible else { return }
        pipVisible = visible
        if !visible { pictureInPictureVideoReady(false) }
        if !appActive { executor.setSurfaceVisible(visible) }
    }

    func pictureInPictureVideoReady(_ ready: Bool) {
        pipVideoReady = ready
        publishVideoExposure()
    }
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
            if !self.pipVisible { self.executor.setSurfaceVisible(false) }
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
        guard !stopped else { completion?(.failure(MediaProgramBridgeError.closed)); return }
        let viewport = frame["viewport"] as? [String: Any] ?? [:]
        self.viewport = CGSize(width: (viewport["width"] as? NSNumber)?.doubleValue ?? 0, height: (viewport["height"] as? NSNumber)?.doubleValue ?? 0)
        let generation = attachmentGeneration
        executor.syncFrame(json) { [weak self] result in
            guard let self, !self.stopped else {
                completion?(.failure(MediaProgramBridgeError.closed)); return
            }
            guard case let .success(reply) = result, reply["ok"] as? Bool == true else { completion?(result); return }
            // Room uses this receipt for ordered document delivery, even without
            // a visible surface. Only the UI attachment belongs to this generation.
            guard self.appActive, self.attachmentGeneration == generation else {
                completion?(result)
                return
            }
            let finish: MediaProgramBridge.Completion = { [weak self] visibility in
                guard let self, !self.stopped else {
                    completion?(.failure(MediaProgramBridgeError.closed)); return
                }
                guard case let .success(policy) = visibility, policy["ok"] as? Bool == true else { completion?(visibility); return }
                guard self.appActive, self.attachmentGeneration == generation else {
                    completion?(result)
                    return
                }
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
        for state in executor.states {
            guard let source = state["source"] as? [String: Any], let key = source["key"] as? String else { continue }
            if source["kind"] as? String == MediaDefaults.kindVideo {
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
            bar.update(state, docked: docked)
            bar.send = { [weak self, weak bar] action in
                guard let self, let instance = (bar?.state["instance"] as? NSNumber)?.uint64Value else { return }
                self.executor.control(key:key, instance:instance, action:action)
            }
            bar.isHidden = state["controls"] as? Bool != true
            if source["kind"] as? String == MediaDefaults.kindVideo, state["video_draw_enabled"] as? Bool != true {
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
        let ready = pipVideoReady || surfaces.values.contains { $0.playerLayer.isReadyForDisplay && $0.playerLayer.player?.currentItem != nil }
        view?.setNativeMediaActive(ready)
        guard ready != videoExposed else { return }
        videoExposed = ready
        onVideoPresented?(ready)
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
        let dockStep = MediaDefaults.controlDockRowHeight + MediaDefaults.controlDockRowSpacing
        let dockHeight = min(CGFloat(dockCount) * dockStep, root.bounds.height * MediaDefaults.controlDockMaxHeightRatio)
        let dockInset = MediaDefaults.controlDockHorizontalInset
        audioDock.frame = CGRect(
            x: dockInset,
            y: max(0, root.bounds.height - root.safeAreaInsets.bottom - dockHeight),
            width: max(0, root.bounds.width - dockInset * 2),
            height: dockHeight
        )
        audioDock.contentSize = CGSize(width: audioDock.bounds.width, height: CGFloat(dockCount) * dockStep)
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
            if let rect, rect.width > 0, rect.height > 0, source["global"] as? Bool != true {
                bars[key]?.frame = rect
            } else {
                bars[key]?.frame = CGRect(x: 0, y: dock, width: audioDock.bounds.width, height: MediaDefaults.controlDockRowHeight)
                if state["controls"] as? Bool == true { dock += dockStep }
            }
        }
    }
}
