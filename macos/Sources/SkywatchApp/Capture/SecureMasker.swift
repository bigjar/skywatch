import Foundation
import CoreGraphics
import CoreImage

enum SecureMasker {
    /// Applies opaque black masks over any focused AXSecureTextField before frames leave the device.
    /// `captureRect` is in top-left logical display coordinates.
    static func redact(cgImage: CGImage, captureRect: CGRect) -> CGImage {
        let sensitiveRects = AXTreeInspector.focusedSecureFieldRects()
        guard !sensitiveRects.isEmpty else { return cgImage }

        let imgW = CGFloat(cgImage.width)
        let imgH = CGFloat(cgImage.height)
        guard captureRect.width > 0, captureRect.height > 0 else { return cgImage }

        let scaleX = imgW / captureRect.width
        let scaleY = imgH / captureRect.height

        guard let colorSpace = cgImage.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: cgImage.width,
                  height: cgImage.height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return cgImage
        }

        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: imgW, height: imgH))
        ctx.setFillColor(CGColor(red: 0.05, green: 0.05, blue: 0.06, alpha: 1.0))

        for rect in sensitiveRects {
            let intersection = rect.intersection(captureRect)
            if intersection.isNull || intersection.isEmpty { continue }
            let localX = (intersection.origin.x - captureRect.origin.x) * scaleX
            let localTopY = (intersection.origin.y - captureRect.origin.y) * scaleY
            let localW = intersection.width * scaleX
            let localH = intersection.height * scaleY
            // CGContext origin is bottom-left
            let flippedY = imgH - localTopY - localH
            ctx.fill(CGRect(x: localX, y: flippedY, width: localW, height: localH))
        }

        return ctx.makeImage() ?? cgImage
    }
}
