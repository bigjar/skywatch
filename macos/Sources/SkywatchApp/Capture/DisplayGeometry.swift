import Foundation
import AppKit
import CoreGraphics

enum DisplayTopology {
    /// Returns all connected displays mapped to top-left global CG logical coordinates.
    @MainActor
    static func allDisplays() -> [(screen: NSScreen, descriptor: DisplayDescriptor, cgRect: CGRect)] {
        let mainID = CGMainDisplayID()
        let mainBounds = CGDisplayBounds(mainID)
        let primaryHeight = mainBounds.height

        return NSScreen.screens.compactMap { screen in
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            let displayID = CGDirectDisplayID(num.uint32Value)
            let appKitFrame = screen.frame
            // Convert AppKit bottom-left frame to global CG top-left coordinates
            let cgY = primaryHeight - (appKitFrame.origin.y + appKitFrame.size.height)
            let cgRect = CGRect(
                x: appKitFrame.origin.x,
                y: cgY,
                width: appKitFrame.size.width,
                height: appKitFrame.size.height
            )
            let desc = DisplayDescriptor(
                id: displayID,
                x: Double(cgRect.origin.x),
                y: Double(cgRect.origin.y),
                width: Double(cgRect.size.width),
                height: Double(cgRect.size.height),
                scale: Double(screen.backingScaleFactor),
                isPrimary: displayID == mainID
            )
            return (screen, desc, cgRect)
        }
    }

    @MainActor
    static func primaryGeometry() -> ScreenGeometry {
        let mainID = CGMainDisplayID()
        let bounds = CGDisplayBounds(mainID)
        let scale = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == mainID
        })?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        return ScreenGeometry(width: Double(bounds.width), height: Double(bounds.height), scale: Double(scale))
    }
}
