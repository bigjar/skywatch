import Foundation
import AppKit
import ScreenCaptureKit
import CoreMedia
import CoreImage
import ImageIO
import UniformTypeIdentifiers

final class ScreenStreamer: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let videoQueue = DispatchQueue(label: "com.skywatch.screenstream", qos: .userInitiated)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private var lastLumaGrid: [UInt8]?
    private var lastSentTime: Date = .distantPast
    private var displayRect: CGRect = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var isRunning = false

    private(set) var blockedBundleIDs: Set<String> = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.apple.keychainaccess",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc"
    ]

    var onFrameJPEG: ((Data) -> Void)?
    var onActiveDisplayChanged: ((WireRect) -> Void)?

    func switchToDisplay(containing globalRect: CGRect) async {
        let center = CGPoint(x: globalRect.midX, y: globalRect.midY)
        let displaysInfo: [(descriptor: DisplayDescriptor, cgRect: CGRect)] = await MainActor.run {
            DisplayTopology.allDisplays().map { ($0.descriptor, $0.cgRect) }
        }
        guard let target = displaysInfo.first(where: { $0.cgRect.contains(center) }) else { return }
        if target.descriptor.id != activeDisplayID {
            NSLog("[Skywatch][Capture] Switching live stream to display \(target.descriptor.id) (\(target.cgRect))")
            activeDisplayID = target.descriptor.id
            if isRunning {
                await stop()
                await start()
            }
        }
    }

    func updateBlockedApps(_ bundleIDs: [String]) async {
        let next = Set(bundleIDs)
        guard next != blockedBundleIDs else { return }
        blockedBundleIDs = next
        if isRunning {
            await stop()
            await start()
        }
    }

    func start() async {
        guard !isRunning else { return }
        guard PermissionManager.hasScreenRecording() else {
            NSLog("[Skywatch][Capture] Screen Recording permission not granted.")
            return
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let displaysInfo: [(descriptor: DisplayDescriptor, cgRect: CGRect)] = await MainActor.run {
                DisplayTopology.allDisplays().map { ($0.descriptor, $0.cgRect) }
            }
            let targetID = activeDisplayID
            guard let display = content.displays.first(where: { $0.displayID == targetID })
                ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() })
                ?? content.displays.first else {
                NSLog("[Skywatch][Capture] No display available.")
                return
            }

            activeDisplayID = display.displayID
            if let matchedInfo = displaysInfo.first(where: { $0.descriptor.id == display.displayID }) {
                displayRect = matchedInfo.cgRect
            } else {
                displayRect = CGRect(x: 0, y: 0, width: CGFloat(display.width), height: CGFloat(display.height))
            }
            onActiveDisplayChanged?(WireRect(displayRect))

            // Exclude Skywatch's own overlay/HUD AND user-configured privacy-blocked apps!
            let myPid = ProcessInfo.processInfo.processIdentifier
            let excludedApps = content.applications.filter { app in
                app.processID == myPid || blockedBundleIDs.contains(app.bundleIdentifier)
            }
            let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])

            let maxWidth: Int = 1280
            let aspect = Double(display.height) / max(1.0, Double(display.width))
            let targetW = min(display.width, maxWidth)
            let targetH = max(2, Int((Double(targetW) * aspect).rounded()) & ~1)

            let config = SCStreamConfiguration()
            config.width = targetW
            config.height = targetH
            config.minimumFrameInterval = CMTime(value: 1, timescale: 2) // up to 2 FPS
            config.queueDepth = 3
            config.showsCursor = true
            config.pixelFormat = kCVPixelFormatType_32BGRA

            let scStream = SCStream(filter: filter, configuration: config, delegate: self)
            try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
            try await scStream.startCapture()
            self.stream = scStream
            self.isRunning = true
            self.lastLumaGrid = nil
            NSLog("[Skywatch][Capture] ScreenCaptureKit started (\(targetW)x\(targetH), excluded \(excludedApps.count) apps).")
        } catch {
            NSLog("[Skywatch][Capture] Failed to start ScreenCaptureKit: \(error.localizedDescription)")
        }
    }

    func stop() async {
        guard isRunning else { return }
        isRunning = false
        if let stream {
            try? await stream.stopCapture()
        }
        stream = nil
        lastLumaGrid = nil
    }

    /// Captures a 1:1 high-resolution full-screen or ROI image on demand (multi-display aware) for L2 SoM/Vision grounding.
    func captureHDFrame(requestId: String, roi: WireRect?) async -> (HDFrameMetadata, Data)? {
        guard PermissionManager.hasScreenRecording() else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let displaysInfo: [(descriptor: DisplayDescriptor, cgRect: CGRect)] = await MainActor.run {
                DisplayTopology.allDisplays().map { ($0.descriptor, $0.cgRect) }
            }

            // Pick display containing ROI center, or fall back to primary display
            let chosenInfo: (descriptor: DisplayDescriptor, cgRect: CGRect)?
            if let roi {
                let center = CGPoint(x: roi.x + roi.w / 2, y: roi.y + roi.h / 2)
                chosenInfo = displaysInfo.first(where: { $0.cgRect.contains(center) }) ?? displaysInfo.first(where: { $0.descriptor.isPrimary }) ?? displaysInfo.first
            } else {
                chosenInfo = displaysInfo.first(where: { $0.descriptor.isPrimary }) ?? displaysInfo.first
            }

            let targetDisplayID = chosenInfo?.descriptor.id ?? CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == targetDisplayID }) ?? content.displays.first else {
                return nil
            }

            let myPid = ProcessInfo.processInfo.processIdentifier
            let excludedApps = content.applications.filter { app in
                app.processID == myPid || blockedBundleIDs.contains(app.bundleIdentifier)
            }
            let filter = SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])

            let scale = CGFloat(chosenInfo?.descriptor.scale ?? 2.0)
            let globalDisplayRect = chosenInfo?.cgRect ?? CGRect(x: 0, y: 0, width: CGFloat(display.width), height: CGFloat(display.height))

            let config = SCStreamConfiguration()
            config.showsCursor = true

            var captureGlobalRect = globalDisplayRect
            if let roi {
                let intersected = roi.cgRect.intersection(globalDisplayRect)
                if !intersected.isNull && intersected.width >= 32 && intersected.height >= 32 {
                    captureGlobalRect = intersected
                    // sourceRect is in display-local coordinates
                    config.sourceRect = CGRect(
                        x: intersected.origin.x - globalDisplayRect.origin.x,
                        y: intersected.origin.y - globalDisplayRect.origin.y,
                        width: intersected.width,
                        height: intersected.height
                    )
                    config.width = Int(intersected.width * scale)
                    config.height = Int(intersected.height * scale)
                } else {
                    let factor = min(scale, 1920.0 / max(1, globalDisplayRect.width))
                    config.width = Int(globalDisplayRect.width * factor)
                    config.height = Int(globalDisplayRect.height * factor)
                }
            } else {
                let factor = min(scale, 1920.0 / max(1, globalDisplayRect.width))
                config.width = Int(globalDisplayRect.width * factor)
                config.height = Int(globalDisplayRect.height * factor)
            }

            let cgImg = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let redacted = SecureMasker.redact(cgImage: cgImg, captureRect: captureGlobalRect)
            guard let jpeg = encodeJPEG(redacted, quality: 0.86) else { return nil }

            let meta = HDFrameMetadata(
                requestId: requestId,
                originX: Double(captureGlobalRect.origin.x),
                originY: Double(captureGlobalRect.origin.y),
                logicalW: Double(captureGlobalRect.width),
                logicalH: Double(captureGlobalRect.height)
            )
            return (meta, jpeg)
        } catch {
            NSLog("[Skywatch][Capture] HD capture failed: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, isRunning else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = ciImage.extent
        guard extent.width > 0, extent.height > 0,
              let cgImg = ciContext.createCGImage(ciImage, from: extent) else {
            return
        }

        let grid = computeLumaGrid(cgImg)
        let now = Date()
        let elapsed = now.timeIntervalSince(lastSentTime)
        if let prev = lastLumaGrid, elapsed < 10.0 {
            let diff = meanAbsDiff(prev, grid)
            if diff < 2.2 {
                return
            }
        }
        lastLumaGrid = grid
        lastSentTime = now

        let redacted = SecureMasker.redact(cgImage: cgImg, captureRect: displayRect)
        if let jpeg = encodeJPEG(redacted, quality: 0.68) {
            onFrameJPEG?(jpeg)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("[Skywatch][Capture] Stream stopped with error: \(error.localizedDescription)")
        isRunning = false
    }

    // MARK: - Image Utilities

    private func encodeJPEG(_ image: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let opts = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(dest, image, opts)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    private func computeLumaGrid(_ image: CGImage) -> [UInt8] {
        let w = 16
        let h = 16
        var pixels = [UInt8](repeating: 0, count: w * h)
        let cs = CGColorSpaceCreateDeviceGray()
        if let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) {
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return pixels
    }

    private func meanAbsDiff(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 255.0 }
        var total = 0
        for i in 0..<a.count {
            total += abs(Int(a[i]) - Int(b[i]))
        }
        return Double(total) / Double(a.count)
    }
}
