import Foundation
import AppKit
import AVFoundation
import CoreGraphics
import ScreenCaptureKit

enum PermissionManager {
    static func hasScreenRecording() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func requestScreenRecording() {
        // Trigger both legacy CG prompt and ScreenCaptureKit enumeration so macOS 15/26
        // immediately pops the system prompt and auto-registers Skywatch in Privacy_ScreenCapture.
        CGRequestScreenCaptureAccess()
        Task {
            _ = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            try? await Task.sleep(nanoseconds: 400_000_000)
            await MainActor.run {
                openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
            }
        }
    }

    static func hasAccessibility() -> Bool {
        AXIsProcessTrusted()
    }

    static func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        }
    }

    static func hasMicrophone() -> Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    static func requestMicrophone(completion: @escaping (Bool) -> Void) {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    completion(granted)
                }
            }
        case .denied, .restricted:
            openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
            completion(false)
        case .authorized:
            completion(true)
        @unknown default:
            completion(false)
        }
    }

    static func relaunchApp() {
        let appURL = Bundle.main.bundleURL
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-n", appURL.path]
        try? proc.run()
        NSApp.terminate(nil)
    }

    private static func openSystemSettings(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }
}
