import Foundation
import CoreGraphics

/// Page bitmaps and image shapes share this draw. `CGContext.draw` keeps the
/// image's top row at the top of the bitmap; `UIImage` then presents that row
/// at the top of the view. Fills in the same context use a bottom-left origin.
enum CoursewareBitmapDraw {
    static func image(_ image: CGImage, in rect: CGRect, context: CGContext) {
        context.draw(image, in: rect)
    }
}

/// Applied in courseware/world coordinates before the shared ink packet.
/// Only the canonical nested rect of a video slot may expose the native layer.
enum CoursewareMediaHoles {
    /// Top-left slot inside the page, expressed in the offscreen context.
    /// The page image is upright in the bitmap, so the slot is mirrored
    /// within the page rect. A full-page slot is unchanged.
    static func presentedSlotRect(
        pageX: Double,
        pageY: Double,
        pageHeight: Double,
        slotX: Double,
        slotY: Double,
        slotWidth: Double,
        slotHeight: Double
    ) -> CGRect {
        CGRect(
            x: CGFloat(pageX + slotX),
            y: CGFloat(pageY + pageHeight - slotY - slotHeight),
            width: CGFloat(slotWidth),
            height: CGFloat(slotHeight)
        )
    }

    static func clear(in context: CGContext, layer: [String: Any], exposed: Bool = true) {
        guard exposed else { return }
        guard layer["render_mode"] as? String == "static_image",
              let page = layer["page"] as? [String: Any],
              let media = page["media"] as? [[String: Any]] else { return }
        let transform = layer["transform"] as? [String: Any] ?? [:]
        let x = (transform["translate_x"] as? NSNumber)?.doubleValue ?? 0
        let y = (transform["translate_y"] as? NSNumber)?.doubleValue ?? 0
        let scale = (transform["scale"] as? NSNumber)?.doubleValue ?? 1
        guard x.isFinite, y.isFinite, scale.isFinite, scale > 0 else { return }
        let pageHeight = ((page["height"] as? NSNumber)?.doubleValue ?? 0) * scale
        guard pageHeight.isFinite, pageHeight > 0 else { return }
        context.saveGState(); defer { context.restoreGState() }
        context.setBlendMode(.destinationOut)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        for slot in media where slot["type"] as? String == MediaDefaults.kindVideo {
            let clip = slot["clip"] as? [String: Any]
            let clipRect = clip?["rect"] as? [String: Any]
            let clipWidth = (clipRect?["width"] as? NSNumber)?.doubleValue ?? 0
            let clipHeight = (clipRect?["height"] as? NSNumber)?.doubleValue ?? 0
            let rect = clipWidth > 0 && clipHeight > 0 ? clipRect : slot["rect"] as? [String: Any]
            guard let rect,
                  let sx = (rect["x"] as? NSNumber)?.doubleValue, let sy = (rect["y"] as? NSNumber)?.doubleValue,
                  let width = (rect["width"] as? NSNumber)?.doubleValue, let height = (rect["height"] as? NSNumber)?.doubleValue,
                  [sx, sy, width, height].allSatisfy({ $0.isFinite }), width > 0, height > 0 else { continue }
            let hole = presentedSlotRect(
                pageX: x,
                pageY: y,
                pageHeight: pageHeight,
                slotX: sx * scale,
                slotY: sy * scale,
                slotWidth: width * scale,
                slotHeight: height * scale
            )
            let radius = clipWidth > 0 ? ((clip?["radius"] as? NSNumber)?.doubleValue ?? 0) * scale : 0
            if radius > 0 {
                context.addPath(CGPath(roundedRect: hole, cornerWidth: radius, cornerHeight: radius, transform: nil))
                context.fillPath()
            } else {
                context.fill(hole)
            }
        }
    }
}
