import AVFoundation
import CoreMedia
import UIKit

final class MediaHost {
    private let boardRoot: UIView
    private weak var drawsKitView: DrawsKitView?
    private let layerHost = UIView()
    private let controlHost = ControlHost()
    private var players: [String: Player] = [:]
    private var showVideoControl = false
    private var videoFileDrawEnable = false
    private var showAudioControl = false
    private var pptAudioControls = false
    private var pptMuted = false
    private var viewportWidth: Float = 0
    private var viewportHeight: Float = 0
    private var boardScale: Float = 1
    var onVideoStatus: (([String: Any]) -> Void)?
    var onAudioStatus: (([String: Any]) -> Void)?
    /// Remote bytes belong to the program executor. This host must not open them.
    var programOwnsRemoteMedia = false

    init(boardRoot: UIView, drawsKitView: DrawsKitView) {
        self.boardRoot = boardRoot
        self.drawsKitView = drawsKitView
        layerHost.isUserInteractionEnabled = false
        if let index = boardRoot.subviews.firstIndex(of: drawsKitView) {
            boardRoot.insertSubview(layerHost, at: index)
        } else {
            boardRoot.insertSubview(layerHost, belowSubview: drawsKitView)
        }
        layerHost.frame = boardRoot.bounds
        layerHost.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        controlHost.frame = boardRoot.bounds
        controlHost.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        controlHost.backgroundColor = .clear
        boardRoot.addSubview(controlHost)
    }

    func sync(_ frame: [String: Any]?) {
        let viewport = frame?.dict("viewport")
        viewportWidth = Float(viewport?.double("width") ?? 0)
        viewportHeight = Float(viewport?.double("height") ?? 0)
        let scale = Float(viewport?.double("scale") ?? 100) / 100
        boardScale = scale > 0 ? scale : 1
        let wanted = collectWanted(frame).filter { !programOwnsRemote($0) }
        syncPageClip(frame)
        let showsLocalVideo = wanted.contains { $0.kind == MediaDefaults.kindVideo && !$0.warming }
        if programOwnsRemoteMedia {
            if showsLocalVideo { drawsKitView?.setNativeMediaActive(true) }
        } else {
            drawsKitView?.setNativeMediaActive(showsLocalVideo)
        }
        let keep = Set(wanted.map(\.key))
        for (key, player) in players where !keep.contains(key) {
            player.release()
            players.removeValue(forKey: key)
        }
        for item in wanted {
            if let existing = players[item.key], existing.url == item.url {
                existing.warming = item.warming
                if item.warming { existing.quietPause() }
                layout(existing, rect: item.warming ? nil : item.rect)
                continue
            }
            players[item.key]?.release()
            let player = mount(item)
            players[item.key] = player
            if item.warming { player.quietPause() }
            layout(player, rect: item.warming ? nil : item.rect)
        }
        applyPointerPolicy()
    }

    func play(_ key: String) {
        guard let player = players[key], !player.warming else { return }
        player.play()
        emitStatus(player, playing: true)
    }
    func pause(_ key: String) {
        guard let player = players[key], !player.warming else { return }
        player.pause()
        emitStatus(player, playing: false)
    }
    func seek(_ key: String, time: Int) { players[key]?.seek(seconds: Double(time)) }
    func mute(_ key: String, muted: Bool) { players[key]?.mute(muted) }
    func setVolume(_ key: String, volume: Int) { players[key]?.setVolume(volume) }
    func getVolume(_ key: String) -> Int { players[key]?.volume ?? MediaDefaults.defaultAudioVolume }
    func snapshot() -> [[String: Any]] { players.values.filter { !$0.warming }.map { $0.snapshot() } }
    func setShowVideoControl(_ show: Bool) { showVideoControl = show; applyPointerPolicy() }
    func setEnableAudioControl(_ enable: Bool) { showAudioControl = enable; applyPointerPolicy() }
    func setShowPPTAudioControls(_ show: Bool) { pptAudioControls = show; applyPointerPolicy() }
    func setVideoFileDrawEnable(_ enable: Bool) { videoFileDrawEnable = enable; applyPointerPolicy() }
    func soundMuteForPPT(_ mute: Bool) {
        pptMuted = mute
        players.values.filter { $0.mediaId != nil }.forEach { $0.mute(mute) }
    }

    func destroy() {
        if !programOwnsRemoteMedia { drawsKitView?.setNativeMediaActive(false) }
        players.values.forEach { $0.release() }
        players.removeAll()
        layerHost.removeFromSuperview()
        controlHost.removeFromSuperview()
    }

    private func mount(_ item: Wanted) -> Player {
        let player = AVPlayer(url: URL(string: item.url) ?? URL(fileURLWithPath: item.url))
        let view = PlayerView()
        view.playerLayer.player = player
        view.backgroundColor = MediaDefaults.surfacePlaceholder
        view.layer.anchorPoint = .zero
        view.posterView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.posterView.contentMode = .scaleAspectFit
        view.posterView.isHidden = item.poster == nil
        view.addSubview(view.posterView)
        if let poster = item.poster, let posterURL = URL(string: poster) {
            URLSession.shared.dataTask(with: posterURL) { data, _, _ in
                guard let data, let image = UIImage(data: data) else { return }
                DispatchQueue.main.async {
                    guard view.window != nil || view.superview != nil else { return }
                    view.posterView.image = image
                }
            }.resume()
        }
        view.readyObservation = view.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak view] layer, _ in
            DispatchQueue.main.async {
                view?.posterView.isHidden = layer.isReadyForDisplay
            }
        }
        layerHost.addSubview(view)
        player.pause()
        if pptMuted && item.mediaId != nil { player.isMuted = true }
        let button = PlayButton(type: .system)
        button.key = item.key
        button.tintColor = .white
        button.backgroundColor = UIColor.black.withAlphaComponent(MediaDefaults.controlScrimAlpha)
        button.layer.cornerRadius = MediaDefaults.controlCornerRadius
        button.accessibilityIdentifier = "drawskitClassroomMediaPlay"
        button.addTarget(self, action: #selector(togglePlay(_:)), for: .touchUpInside)
        button.isHidden = item.warming || item.kind != MediaDefaults.kindVideo || !videoControlsVisible
        controlHost.addSubview(button)
        view.isHidden = item.warming
        return Player(item: item, player: player, view: view, playButton: button)
    }

    private func layout(_ player: Player?, rect: ViewportCoords.ScreenRect?) {
        guard let player, let view = player.view else { return }
        guard let rect else {
            view.isHidden = true
            player.playButton?.isHidden = true
            return
        }
        view.isHidden = false
        let cover = MediaDefaults.playerEdgeCoverPx
        let coverScale = rect.width > cover * 2 && rect.height > cover * 2
            ? min((rect.width - cover * 2) / rect.width, (rect.height - cover * 2) / rect.height)
            : 1
        let pageWidth = rect.pageWidth > 0 ? rect.pageWidth : rect.width / max(boardScale, 1)
        let pageHeight = rect.pageHeight > 0 ? rect.pageHeight : rect.height / max(boardScale, 1)
        let origin = viewportPointToView(rect.x + cover, rect.y + cover)
        let unit = viewportPointToView(1, 0)
        let unitOrigin = viewportPointToView(0, 0)
        let pixelsPerScreen = max(unit.0 - unitOrigin.0, 1)
        if view.bounds.size != CGSize(width: CGFloat(pageWidth), height: CGFloat(pageHeight)) {
            view.bounds = CGRect(x: 0, y: 0, width: CGFloat(pageWidth), height: CGFloat(pageHeight))
        }
        let fitted = pageWidth > 0 ? CGFloat(rect.width / pageWidth) : 1
        view.layer.position = CGPoint(x: origin.0, y: origin.1)
        view.transform = CGAffineTransform(
            scaleX: fitted * pixelsPerScreen * CGFloat(coverScale),
            y: fitted * pixelsPerScreen * CGFloat(coverScale)
        )
        view.layer.cornerRadius = CGFloat(rect.pageRadius)
        view.layer.masksToBounds = true
        view.posterView.frame = view.bounds
        placeControl(player, rect: rect)
    }

    private func placeControl(_ player: Player, rect: ViewportCoords.ScreenRect) {
        guard let button = player.playButton, let drawsKitView else { return }
        let origin = viewportPointToView(rect.x, rect.y)
        let corner = viewportPointToView(rect.x + rect.width, rect.y + rect.height)
        let local = drawsKitView.convert(
            CGRect(x: origin.0, y: origin.1, width: corner.0 - origin.0, height: corner.1 - origin.1),
            to: controlHost
        )
        let height = MediaDefaults.controlBarHeight
        button.frame = CGRect(
            x: local.minX,
            y: max(local.minY, local.maxY - height),
            width: local.width,
            height: height
        )
        button.isHidden = player.kind != MediaDefaults.kindVideo
            || !videoControlsVisible
            || local.width < MediaDefaults.controlButtonSide
        refreshControl(player)
    }

    private func syncPageClip(_ frame: [String: Any]?) {
        guard let layer = CoursewareRead.getCoursewareLayer(frame),
              let page = ViewportCoords.coursewarePageScreen(frame: frame, layer: layer) else {
            layerHost.layer.mask = nil
            return
        }
        let origin = viewportPointToView(page.x, page.y)
        let corner = viewportPointToView(page.x + page.width, page.y + page.height)
        let mask = CAShapeLayer()
        mask.path = UIBezierPath(rect: CGRect(
            x: origin.0, y: origin.1, width: corner.0 - origin.0, height: corner.1 - origin.1
        )).cgPath
        layerHost.layer.mask = mask
    }

    /// Screen rects are in the frame viewport. Place them with the same contain the bitmap uses.
    private func viewportPointToView(_ x: Float, _ y: Float) -> (CGFloat, CGFloat) {
        guard let view = drawsKitView,
              viewportWidth > 0,
              viewportHeight > 0,
              view.bounds.width > 0,
              view.bounds.height > 0
        else {
            return ViewportCoords.screenToViewPixels(view: drawsKitView, screenX: x, screenY: y)
        }
        let placed = ViewportPlacement.contain(
            sourceWidth: viewportWidth,
            sourceHeight: viewportHeight,
            destWidth: Float(view.bounds.width),
            destHeight: Float(view.bounds.height)
        )
        let point = ViewportPlacement.sourcePointToView(
            sourceX: x,
            sourceY: y,
            placed: placed,
            sourceWidth: viewportWidth,
            sourceHeight: viewportHeight
        )
        return (CGFloat(point.0), CGFloat(point.1))
    }

    private func programOwnsRemote(_ item: Wanted) -> Bool {
        programOwnsRemoteMedia && (item.url.hasPrefix("http://") || item.url.hasPrefix("https://"))
    }

    private var videoControlsVisible: Bool { showVideoControl && !videoFileDrawEnable }

    private func applyPointerPolicy() {
        for player in players.values {
            player.view?.isUserInteractionEnabled = false
            player.playButton?.isHidden = player.warming || player.kind != MediaDefaults.kindVideo || !videoControlsVisible
            refreshControl(player)
        }
    }

    private func refreshControl(_ player: Player) {
        let name = player.wantsPlay ? "pause.fill" : "play.fill"
        player.playButton?.setImage(UIImage(systemName: name), for: .normal)
    }

    @objc private func togglePlay(_ sender: UIButton) {
        guard let button = sender as? PlayButton, let player = players[button.key] else { return }
        if player.wantsPlay { pause(button.key) } else { play(button.key) }
    }

    private func emitStatus(_ player: Player, playing: Bool) {
        guard !player.warming else { return }
        var payload = player.snapshot()
        payload["status"] = playing
            ? (player.kind == MediaDefaults.kindVideo
                ? DrawsKitConstants.DrawsKitVideoStatus.DRAWSKIT_VIDEO_STATUS_PLAYING
                : DrawsKitConstants.DrawsKitAudioStatus.DRAWSKIT_AUDIO_STATUS_PLAYING)
            : (player.kind == MediaDefaults.kindVideo
                ? DrawsKitConstants.DrawsKitVideoStatus.DRAWSKIT_VIDEO_STATUS_PAUSED
                : DrawsKitConstants.DrawsKitAudioStatus.DRAWSKIT_AUDIO_STATUS_PAUSED)
        if player.kind == MediaDefaults.kindVideo { onVideoStatus?(payload) }
        else { onAudioStatus?(payload) }
        refreshControl(player)
    }

    private func collectWanted(_ frame: [String: Any]?) -> [Wanted] {
        guard let frame else { return [] }
        var wanted: [Wanted] = []
        if let layer = CoursewareRead.getCoursewareLayer(frame),
           layer.string("render_mode") == EngineDefaults.coursewareRenderModeStaticImage {
            let fileId = layer.string("resource_id")
            let media = layer.dict("page")?.array("media") ?? []
            for item in media {
                guard let slot = item as? [String: Any] else { continue }
                let mediaId = slot.string("media_id")
                let url = slot.string("url")
                guard !mediaId.isEmpty, !url.isEmpty else { continue }
                let isFile = layer.string("source_type") == MediaDefaults.sourceTypeVideo
                let key = isFile ? MediaDefaults.fileKey(fileId) : MediaDefaults.slotKey(fileId: fileId, mediaId: mediaId)
                let poster = slot.string("poster")
                wanted.append(Wanted(
                    key: key,
                    kind: slot.string("type", default: MediaDefaults.kindVideo),
                    url: url,
                    rect: ViewportCoords.mediaSlotToScreen(frame: frame, slot: slot, layer: layer),
                    mediaId: isFile ? nil : mediaId,
                    poster: poster.isEmpty ? nil : poster,
                    global: false
                ))
            }
            for item in layer.array("prepared_media") ?? [] {
                guard let slot = item as? [String: Any] else { continue }
                let mediaId = slot.string("media_id")
                let url = slot.string("url")
                guard !mediaId.isEmpty, !url.isEmpty else { continue }
                let isFile = layer.string("source_type") == MediaDefaults.sourceTypeVideo
                let key = isFile ? MediaDefaults.fileKey(fileId) : MediaDefaults.slotKey(fileId: fileId, mediaId: mediaId)
                if wanted.contains(where: { $0.key == key }) { continue }
                wanted.append(Wanted(
                    key: key,
                    kind: slot.string("type", default: MediaDefaults.kindVideo),
                    url: url,
                    rect: nil,
                    mediaId: isFile ? nil : mediaId,
                    global: false,
                    warming: true
                ))
            }
        }
        let layers = frame["layers"] as? [Any] ?? []
        for item in layers {
            guard let entry = item as? [String: Any],
                  entry.string("type") == RenderDefaults.renderLayerShapes else { continue }
            let shapes = entry.array("shapes") ?? []
            for shapeItem in shapes {
                guard let shape = shapeItem as? [String: Any],
                      shape.string("type") == MediaDefaults.shapeTypeAudio else { continue }
                let id = shape.string("id")
                let url = shape.string("url")
                let bounds = shape.dict("bounds")
                let global = shape["global"] as? Bool ?? false
                if global { continue }
                wanted.append(Wanted(
                    key: MediaDefaults.elementKey(id),
                    kind: MediaDefaults.kindAudio,
                    url: url,
                    rect: global || bounds == nil
                        ? nil
                        : ViewportCoords.sceneRectToScreen(
                            frame: frame,
                            x: Float(bounds?.double("x") ?? 0),
                            y: Float(bounds?.double("y") ?? 0),
                            width: Float(bounds?.double("width") ?? 0),
                            height: Float(bounds?.double("height") ?? 0)
                        ),
                    mediaId: id,
                    global: global
                ))
            }
        }
        if let session = frame["session"] as? [String: Any],
           let audio = session["global_audio"] as? [[String: Any]] {
            for entry in audio {
                guard let id = entry["element_id"] as? String, let url = entry["url"] as? String else { continue }
                wanted.append(Wanted(key: MediaDefaults.elementKey(id), kind: MediaDefaults.kindAudio,
                                     url: url, rect: nil, mediaId: id, global: true))
            }
        }
        return wanted
    }

    private struct Wanted {
        let key: String
        let kind: String
        let url: String
        let rect: ViewportCoords.ScreenRect?
        let mediaId: String?
        var poster: String? = nil
        let global: Bool
        var warming = false
    }

    private final class Player {
        let key: String
        let kind: String
        let url: String
        let mediaId: String?
        let global: Bool
        let player: AVPlayer
        let view: PlayerView?
        let playButton: PlayButton?
        var warming: Bool
        var wantsPlay = false
        var volume: Int = MediaDefaults.defaultAudioVolume

        init(item: Wanted, player: AVPlayer, view: PlayerView, playButton: PlayButton?) {
            self.key = item.key
            self.kind = item.kind
            self.url = item.url
            self.mediaId = item.mediaId
            self.global = item.global
            self.player = player
            self.view = view
            self.playButton = playButton
            self.warming = item.warming
        }

        func quietPause() {
            wantsPlay = false
            player.pause()
        }

        func play() {
            wantsPlay = true
            player.playImmediately(atRate: MediaDefaults.normalPlaybackRate)
        }
        func pause() {
            wantsPlay = false
            player.pause()
        }
        func seek(seconds: Double) {
            player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
        }
        func mute(_ muted: Bool) { player.isMuted = muted }
        func setVolume(_ volume: Int) {
            self.volume = volume
            player.volume = Float(volume) / Float(MediaDefaults.defaultAudioVolume)
        }
        func snapshot() -> [String: Any] {
            let playing = player.rate > 0
            let status = kind == MediaDefaults.kindVideo
                ? (playing
                    ? DrawsKitConstants.DrawsKitVideoStatus.DRAWSKIT_VIDEO_STATUS_PLAYING
                    : DrawsKitConstants.DrawsKitVideoStatus.DRAWSKIT_VIDEO_STATUS_PAUSED)
                : (playing
                    ? DrawsKitConstants.DrawsKitAudioStatus.DRAWSKIT_AUDIO_STATUS_PLAYING
                    : DrawsKitConstants.DrawsKitAudioStatus.DRAWSKIT_AUDIO_STATUS_PAUSED)
            return [
                "key": key,
                "mediaId": mediaId as Any,
                "kind": kind,
                "status": status,
                "position": CMTimeGetSeconds(player.currentTime()),
                "muted": player.isMuted,
                "volume": volume,
            ]
        }
        func release() {
            view?.readyObservation?.invalidate()
            wantsPlay = false
            player.pause()
            view?.removeFromSuperview()
            playButton?.removeFromSuperview()
        }
    }

    private final class ControlHost: UIView {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            let result = super.hitTest(point, with: event)
            return result === self ? nil : result
        }
    }

    private final class PlayButton: UIButton {
        var key = ""
    }

    private final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        let posterView = UIImageView()
        var readyObservation: NSKeyValueObservation?
    }
}
