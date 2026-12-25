import Foundation
import AppKit
import CoreGraphics
import Carbon

final class SafetyMonitor {
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var lastPhysicalPoint: CGPoint?
    private var lastInterruptAt: Date = .distantPast
    private var actingArmedAt: Date = .distantPast

    /// Set true while Skywatch is actively executing actions so physical mouse takeover triggers interrupt.
    var isAgentActing: Bool = false {
        didSet {
            if isAgentActing && !oldValue {
                actingArmedAt = Date()
                lastPhysicalPoint = nil
            }
        }
    }
    /// In Background mode (CGEventPostToPid), physical mouse activity does NOT interrupt so the user
    /// can keep working freely; Esc always remains an instant kill-switch.
    var isBackgroundMode: Bool = false
    var onInterrupt: ((String) -> Void)?

    func start() {
        guard eventTap == nil else { return }
        guard PermissionManager.hasAccessibility() else {
            NSLog("[Skywatch][Safety] Accessibility permission missing; EventTap not started.")
            return
        }

        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<SafetyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
            monitor.handle(type: type, event: event)
            return Unmanaged.passUnretained(event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: selfPtr
        ) else {
            NSLog("[Skywatch][Safety] Failed to create CGEventTap.")
            return
        }

        self.eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        self.runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        NSLog("[Skywatch][Safety] Global Esc & physical-mouse EventTap active.")
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        runLoopSource = nil
        eventTap = nil
    }

    private func handle(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        // Ignore Skywatch's own synthetic events!
        if event.getIntegerValueField(.eventSourceUserData) == InputExecutor.syntheticEventMagic {
            return
        }

        let now = Date()
        if type == .keyDown {
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if keyCode == Int64(kVK_Escape) {
                trigger("esc", now: now)
            }
            return
        }

        guard isAgentActing && !isBackgroundMode else {
            lastPhysicalPoint = event.location
            return
        }

        if type == .leftMouseDown || type == .rightMouseDown {
            trigger("physical_mouse", now: now)
            return
        }

        if type == .mouseMoved {
            // Grace window right after starting an action so residual hand drift after clicking HUD doesn't false-stop
            if now.timeIntervalSince(actingArmedAt) < 0.35 {
                lastPhysicalPoint = event.location
                return
            }
            let pt = event.location
            if let prev = lastPhysicalPoint {
                let dist = hypot(pt.x - prev.x, pt.y - prev.y)
                if dist > 45.0 {
                    lastPhysicalPoint = pt
                    trigger("physical_mouse", now: now)
                }
            } else {
                lastPhysicalPoint = pt
            }
        }
    }

    private func trigger(_ reason: String, now: Date) {
        guard now.timeIntervalSince(lastInterruptAt) > 0.25 else { return }
        lastInterruptAt = now
        DispatchQueue.main.async { [weak self] in
            self?.onInterrupt?(reason)
        }
    }
}
