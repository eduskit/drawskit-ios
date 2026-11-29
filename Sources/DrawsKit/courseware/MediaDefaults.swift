import UIKit

enum MediaDefaults {
    static let kindVideo = "video"
    /// Matches Rust `MediaStrokeAlign::Inside`.
    static let strokeAlignInside = "inside"
    /// Matches Rust `defaults::MEDIA_PLAYER_EDGE_COVER_PX`.
    static let playerEdgeCoverPx: Float = 1
    /// Matches Rust `defaults::MEDIA_SURFACE_PLACEHOLDER`.
    static let surfacePlaceholder = UIColor(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 17.0 / 255.0, alpha: 1)
    static let kindAudio = "audio"
    static let sourceTypeVideo = "video"
    static let shapeTypeAudio = "audio"
    static let keyPrefixSlot = "slot"
    static let keyPrefixFile = "file"
    static let keyPrefixElement = "element"
    static let keySeparator = ":"
    static let defaultAudioWidth = 240.0
    static let defaultAudioHeight = 48.0
    static let defaultPageWidth = 1280.0
    static let defaultPageHeight = 720.0
    static let defaultAudioVolume = 100
    static let controlBarHeight: CGFloat = 36
    static let controlButtonSide: CGFloat = 44
    static let controlCornerRadius: CGFloat = 6
    static let controlScrimAlpha: CGFloat = 0.56
    static let controlDockAlpha: CGFloat = 0.72
    static let controlPlayButtonSize: CGFloat = 48
    static let controlMuteButtonSize: CGFloat = 32
    static let controlMuteInset: CGFloat = 10
    static let controlSeekHeight: CGFloat = 24
    static let controlDockRowHeight: CGFloat = 52
    static let controlDockRowSpacing: CGFloat = 4
    static let controlDockHorizontalInset: CGFloat = 8
    static let controlDockMaxHeightRatio: CGFloat = 0.35
    static let controlDockButtonSize: CGFloat = 28
    static let controlDockButtonInset: CGFloat = 6
    static let controlDockCornerRadius: CGFloat = 8
    static let controlButtonBorderWidth: CGFloat = 1
    static let controlButtonBorderAlpha: CGFloat = 0.24
    static let controlPlaySymbolSize: CGFloat = 20
    static let controlMuteSymbolSize: CGFloat = 15
    static let controlScrimColor = UIColor(red: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: controlScrimAlpha)
    static let controlDockColor = UIColor(red: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: controlDockAlpha)
    static let normalPlaybackRate: Float = 1
    static let syncIntervalMs: TimeInterval = 0.5
    static let syncMessageType = "drawskit_media_status"
    static let syncActionPlay = "play"
    static let syncActionPause = "pause"
    static let syncActionSeek = "seek"
    static let syncActionState = "state"
    static let actionRetry = "retry"
    static let actionMute = "mute"

    private static func component(_ id: String) -> String {
        let hex = Array("0123456789ABCDEF".utf8)
        var result = [UInt8]()
        for byte in id.utf8 {
            if (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || [45, 46, 95, 126].contains(byte) {
                result.append(byte)
            } else {
                result.append(contentsOf: [37, hex[Int(byte >> 4)], hex[Int(byte & 15)]])
            }
        }
        return String(decoding: result, as: UTF8.self)
    }

    static func slotKey(fileId: String, mediaId: String) -> String {
        [keyPrefixSlot, component(fileId), component(mediaId)].joined(separator: keySeparator)
    }

    static func fileKey(_ fileId: String) -> String {
        [keyPrefixFile, component(fileId)].joined(separator: keySeparator)
    }

    static func elementKey(_ elementId: String) -> String {
        [keyPrefixElement, component(elementId)].joined(separator: keySeparator)
    }
}
