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
    private var isRunning = false

    var onFrameJPEG: ((Data) -> Void)?

    func start() async {
        guard !isRunning else { return }
        guard PermissionManager.hasScreenRecording() else {
            NSLog("[Skywatch][Capture] Screen Recording permission not granted.")
            return
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let mainDisplayID = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == mainDisplayID }) ?? content.displays.first else {
                NSLog("[Skywatch][Capture] No display available.")
                return
            }

            displayRect = CGRect(x: 0, y: 0, width: CGFloat(display.width), height: CGFloat(display.height))

            // Exclude our entire process (Overlay + HUD + ConfirmSheet) so the AI never sees its own annotations!
            let myPid = ProcessInfo.processInfo.processIdentifier
            let selfApps = content.applications.filter { $0.processID == myPid }
            let filter = SCContentFilter(display: display, excludingApplications: selfApps, exceptingWindows: [])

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
            NSLog("[Skywatch][Capture] ScreenCaptureKit started (\(targetW)x\(targetH), self-excluded).")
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

    /// Captures a 1:1 high-resolution full-screen or ROI image on demand for L2 precision grounding.
    func captureHDFrame(requestId: String, roi: WireRect?) async -> (HDFrameMetadata, Data)? {
        guard PermissionManager.hasScreenRecording() else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let mainDisplayID = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == mainDisplayID }) ?? content.displays.first else {
                return nil
            }
            let myPid = ProcessInfo.processInfo.processIdentifier
            let selfApps = content.applications.filter { $0.processID == myPid }
            let filter = SCContentFilter(display: display, excludingApplications: selfApps, exceptingWindows: [])

            let scale = await MainActor.run { NSScreen.main?.backingScaleFactor ?? 2.0 }
            let logicalRect = CGRect(x: 0, y: 0, width: CGFloat(display.width), height: CGFloat(display.height))

            let config = SCStreamConfiguration()
            config.showsCursor = true

            var captureLogicalRect = logicalRect
            if let roi {
                let requested = roi.cgRect.intersection(logicalRect)
                if !requested.isNull && requested.width >= 32 && requested.height >= 32 {
                    captureLogicalRect = requested
                    config.sourceRect = requested
                    config.width = Int(requested.width * scale)
                    config.height = Int(requested.height * scale)
                } else {
                    config.width = Int(logicalRect.width * scale)
                    config.height = Int(logicalRect.height * scale)
                }
            } else {
                // Full screen HD capped cleanly at 1920px wide for fast VLM grounding
                let maxHDWidth: CGFloat = 1920
                let factor = min(scale, maxHDWidth / max(1, logicalRect.width))
                config.width = Int(logicalRect.width * factor)
                config.height = Int(logicalRect.height * factor)
            }

            let cgImg = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let redacted = SecureMasker.redact(cgImage: cgImg, captureRect: captureLogicalRect)
            guard let jpeg = encodeJPEG(redacted, quality: 0.85) else { return nil }

            let meta = HDFrameMetadata(
                requestId: requestId,
                originX: Double(captureLogicalRect.origin.x),
                originY: Double(captureLogicalRect.origin.y),
                logicalW: Double(captureLogicalRect.width),
                logicalH: Double(captureLogicalRect.height)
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

        // Frame-diff throttle: skip sending when display is static (except 10s heartbeat)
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
