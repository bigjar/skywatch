import Foundation
import AppKit
import CoreGraphics
import Carbon

struct ExecutionOutcome {
    var ok: Bool
    var error: String?
    var output: String?
    var uiChanged: Bool
    var postAx: AXWindowSnapshot?
}

final class InputExecutor {
    /// Custom magic tag written to CGEvent.eventSourceUserData so SafetyMonitor
    /// ignores Skywatch's own synthetic pointer/key events.
    static let syntheticEventMagic: Int64 = 0x534B5957 // "SKYW"

    /// macOS internal CGEventFields required for AppKit to route `CGEvent.postToPid` mouse clicks
    /// to a background window (since process-targeted events skip WindowServer hit-testing).
    private static let windowUnderPointerField = CGEventField(rawValue: 91)!
    private static let windowThatCanHandleField = CGEventField(rawValue: 92)!

    private static let sessionChords: [Set<String>] = [
        ["control", "cmd", "q"],
        ["cmd", "shift", "q"],
        ["cmd", "option", "shift", "q"],
        ["cmd", "option", "escape"],
        ["cmd", "option", "shift", "escape"]
    ]

    private static let backgroundBlockedChords: [Set<String>] = [
        ["cmd", "space"],
        ["cmd", "option", "space"],
        ["cmd", "tab"],
        ["cmd", "shift", "tab"],
        ["cmd", "option", "d"]
    ]

    private let source = CGEventSource(stateID: .hidSystemState)
    private let bgSource: CGEventSource?
    private var lastTargetPid: pid_t?
    private let ownPid = ProcessInfo.processInfo.processIdentifier

    init() {
        let src = CGEventSource(stateID: .privateState)
        src?.userData = Self.syntheticEventMagic
        src?.localEventsSuppressionInterval = 0
        self.bgSource = src
    }

    func resetBackgroundTarget() {
        lastTargetPid = nil
    }

    func execute(
        _ cmd: ActionCommandPayload,
        isStillValid: () -> Bool,
        onPointerPreview: ((CGPoint, String?, Bool) -> Void)?
    ) async -> ExecutionOutcome {
        guard isStillValid() else {
            return ExecutionOutcome(ok: false, error: "stale_epoch", output: nil, uiChanged: false, postAx: nil)
        }

        if cmd.executionMode == "background" {
            return await executeInBackground(cmd, isStillValid: isStillValid, onPointerPreview: onPointerPreview)
        }

        // Pure software / hybrid OS tools that don't require pointer movement
        switch cmd.kind {
        case "wait":
            let ms = max(0, min(cmd.ms ?? 250, 10_000))
            try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
            let valid = isStillValid()
            return ExecutionOutcome(ok: valid, error: valid ? nil : "interrupted", output: nil, uiChanged: false, postAx: nil)

        case "open_app":
            guard let appName = cmd.appName, !appName.isEmpty else {
                return ExecutionOutcome(ok: false, error: "missing_app_name", output: nil, uiChanged: false, postAx: nil)
            }
            let (ok, err, pid) = await ApplicationResolver.openAndRaise(named: appName)
            if let pid { lastTargetPid = pid }
            let postAx = await capturePostActionAX(forPid: pid, shouldVerify: ok && (cmd.verifyAfter ?? true), delayMs: 320)
            return ExecutionOutcome(ok: ok, error: err, output: nil, uiChanged: ok, postAx: postAx)

        case "el_press":
            guard let num = cmd.elementNum else {
                return ExecutionOutcome(ok: false, error: "missing_element_num", output: nil, uiChanged: false, postAx: nil)
            }
            let preAx = AXTreeInspector.captureActiveWindowSnapshot(maxElements: 120)
            let (pressed, frame) = AXTreeInspector.pressRegisteredElement(index: num)
            if pressed {
                if let frame {
                    onPointerPreview?(CGPoint(x: frame.midX, y: frame.midY), "press #\(num)", true)
                }
                let postAx = await capturePostActionAX(forPid: nil, shouldVerify: cmd.verifyAfter ?? true, delayMs: 170)
                return ExecutionOutcome(ok: true, error: nil, output: "ax_press:#\(num)", uiChanged: computeUIChanged(pre: preAx, post: postAx), postAx: postAx)
            }
            if let frame {
                let pt = CGPoint(x: frame.midX, y: frame.midY)
                onPointerPreview?(pt, "click #\(num)", true)
                _ = await smoothGlideCursor(to: pt, isStillValid: isStillValid)
                postMouse(type: .leftMouseDown, at: pt, button: .left, clickCount: 1)
                postMouse(type: .leftMouseUp, at: pt, button: .left, clickCount: 1)
                let postAx = await capturePostActionAX(forPid: nil, shouldVerify: cmd.verifyAfter ?? true, delayMs: 170)
                return ExecutionOutcome(ok: true, error: nil, output: "click_fallback:#\(num)", uiChanged: computeUIChanged(pre: preAx, post: postAx), postAx: postAx)
            }
            return ExecutionOutcome(ok: false, error: "element_not_found:#\(num)", output: nil, uiChanged: false, postAx: nil)

        case "el_focus":
            guard let num = cmd.elementNum else {
                return ExecutionOutcome(ok: false, error: "missing_element_num", output: nil, uiChanged: false, postAx: nil)
            }
            let (focused, frame) = AXTreeInspector.focusRegisteredElement(index: num)
            if !focused, let frame {
                let pt = CGPoint(x: frame.midX, y: frame.midY)
                _ = await smoothGlideCursor(to: pt, isStillValid: isStillValid)
                postMouse(type: .leftMouseDown, at: pt, button: .left, clickCount: 1)
                postMouse(type: .leftMouseUp, at: pt, button: .left, clickCount: 1)
            }
            return ExecutionOutcome(ok: focused || frame != nil, error: (focused || frame != nil) ? nil : "element_not_found:#\(num)", output: nil, uiChanged: true, postAx: nil)

        case "el_type":
            guard let num = cmd.elementNum, let text = cmd.text else {
                return ExecutionOutcome(ok: false, error: "missing_el_type_args", output: nil, uiChanged: false, postAx: nil)
            }
            let (focused, frame) = AXTreeInspector.focusRegisteredElement(index: num)
            if !focused, let frame {
                let pt = CGPoint(x: frame.midX, y: frame.midY)
                onPointerPreview?(pt, "type #\(num)", true)
                _ = await smoothGlideCursor(to: pt, isStillValid: isStillValid)
                postMouse(type: .leftMouseDown, at: pt, button: .left, clickCount: 1)
                postMouse(type: .leftMouseUp, at: pt, button: .left, clickCount: 1)
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
            let (typedOk, typedErr) = await pasteViaClipboardPreservingContents(text, isStillValid: isStillValid)
            let postAx = await capturePostActionAX(forPid: nil, shouldVerify: typedOk && (cmd.verifyAfter ?? true), delayMs: 160)
            return ExecutionOutcome(ok: typedOk, error: typedErr, output: nil, uiChanged: typedOk, postAx: postAx)

        case "open_url":
            guard let rawUrl = cmd.url, let url = URL(string: rawUrl) else {
                return ExecutionOutcome(ok: false, error: "invalid_url", output: nil, uiChanged: false, postAx: nil)
            }
            let opened = await MainActor.run { NSWorkspace.shared.open(url) }
            let postAx = await capturePostActionAX(forPid: nil, shouldVerify: opened && (cmd.verifyAfter ?? true), delayMs: 320)
            return ExecutionOutcome(ok: opened, error: opened ? nil : "failed_to_open_url", output: rawUrl, uiChanged: opened, postAx: postAx)

        case "clipboard_read":
            let text = await MainActor.run { NSPasteboard.general.string(forType: .string) ?? "" }
            return ExecutionOutcome(ok: true, error: nil, output: text, uiChanged: false, postAx: nil)

        case "clipboard_write":
            let text = cmd.text ?? ""
            await MainActor.run {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
            }
            return ExecutionOutcome(ok: true, error: nil, output: "copied_\(text.count)_chars", uiChanged: false, postAx: nil)

        case "applescript":
            guard let script = cmd.script, !script.isEmpty else {
                return ExecutionOutcome(ok: false, error: "missing_script", output: nil, uiChanged: false, postAx: nil)
            }
            let (ok, output, err) = await runAppleScript(script)
            let postAx = await capturePostActionAX(forPid: nil, shouldVerify: ok && (cmd.verifyAfter ?? true), delayMs: 180)
            return ExecutionOutcome(ok: ok, error: err, output: output, uiChanged: ok, postAx: postAx)

        default:
            break
        }

        guard PermissionManager.hasAccessibility() else {
            return ExecutionOutcome(ok: false, error: "accessibility_permission_required", output: nil, uiChanged: false, postAx: nil)
        }

        let preAx = (cmd.verifyAfter ?? true) ? AXTreeInspector.captureActiveWindowSnapshot(maxElements: 120) : nil

        // Smooth human-like pointer glide + visual preview before click
        if let x = cmd.x, let y = cmd.y {
            let targetPt = CGPoint(x: x, y: y)
            let isClick = cmd.kind == "click" || cmd.kind == "double_click" || cmd.kind == "right_click"
            onPointerPreview?(targetPt, cmd.kind, false)

            let glideOk = await smoothGlideCursor(to: targetPt, isStillValid: isStillValid)
            guard glideOk else {
                return ExecutionOutcome(ok: false, error: "stale_epoch", output: nil, uiChanged: false, postAx: nil)
            }

            if let delay = cmd.previewMs, delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
            }
            guard isStillValid() else {
                return ExecutionOutcome(ok: false, error: "stale_epoch", output: nil, uiChanged: false, postAx: nil)
            }
            if isClick {
                onPointerPreview?(targetPt, nil, true)
            }
        }

        var ok = true
        var err: String? = nil

        switch cmd.kind {
        case "move":
            guard let x = cmd.x, let y = cmd.y else {
                return ExecutionOutcome(ok: false, error: "missing_xy", output: nil, uiChanged: false, postAx: nil)
            }
            postMouse(type: .mouseMoved, at: CGPoint(x: x, y: y), button: .left)

        case "click":
            guard let x = cmd.x, let y = cmd.y else {
                return ExecutionOutcome(ok: false, error: "missing_xy", output: nil, uiChanged: false, postAx: nil)
            }
            let pt = CGPoint(x: x, y: y)
            postMouse(type: .leftMouseDown, at: pt, button: .left, clickCount: 1)
            postMouse(type: .leftMouseUp, at: pt, button: .left, clickCount: 1)

        case "double_click":
            guard let x = cmd.x, let y = cmd.y else {
                return ExecutionOutcome(ok: false, error: "missing_xy", output: nil, uiChanged: false, postAx: nil)
            }
            let pt = CGPoint(x: x, y: y)
            postMouse(type: .leftMouseDown, at: pt, button: .left, clickCount: 1)
            postMouse(type: .leftMouseUp, at: pt, button: .left, clickCount: 1)
            postMouse(type: .leftMouseDown, at: pt, button: .left, clickCount: 2)
            postMouse(type: .leftMouseUp, at: pt, button: .left, clickCount: 2)

        case "right_click":
            guard let x = cmd.x, let y = cmd.y else {
                return ExecutionOutcome(ok: false, error: "missing_xy", output: nil, uiChanged: false, postAx: nil)
            }
            let pt = CGPoint(x: x, y: y)
            postMouse(type: .rightMouseDown, at: pt, button: .right, clickCount: 1)
            postMouse(type: .rightMouseUp, at: pt, button: .right, clickCount: 1)

        case "drag":
            guard let x = cmd.x, let y = cmd.y, let toX = cmd.toX, let toY = cmd.toY else {
                return ExecutionOutcome(ok: false, error: "missing_drag_coords", output: nil, uiChanged: false, postAx: nil)
            }
            let start = CGPoint(x: x, y: y)
            let end = CGPoint(x: toX, y: toY)
            postMouse(type: .leftMouseDown, at: start, button: .left)
            let steps = 16
            for i in 1...steps {
                guard isStillValid() else {
                    postMouse(type: .leftMouseUp, at: end, button: .left)
                    return ExecutionOutcome(ok: false, error: "stale_epoch", output: nil, uiChanged: false, postAx: nil)
                }
                let t = easeOutCubic(CGFloat(i) / CGFloat(steps))
                let cur = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                postMouse(type: .leftMouseDragged, at: cur, button: .left)
                try? await Task.sleep(nanoseconds: 12_000_000)
            }
            postMouse(type: .leftMouseUp, at: end, button: .left)

        case "scroll":
            let dy = Int32(cmd.dy ?? 0)
            let dx = Int32(cmd.dx ?? 0)
            if let ev = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
                tag(ev)
                ev.post(tap: .cghidEventTap)
            }

        case "type_text":
            guard let text = cmd.text else {
                return ExecutionOutcome(ok: false, error: "missing_text", output: nil, uiChanged: false, postAx: nil)
            }
            let needsIMEBypass = text.contains(where: { !$0.isASCII }) || text.count > 12
            if needsIMEBypass {
                (ok, err) = await pasteViaClipboardPreservingContents(text, isStillValid: isStillValid)
            } else {
                (ok, err) = await typeASCIIUnicode(text, isStillValid: isStillValid)
            }

        case "hotkey":
            guard let keys = cmd.keys, !keys.isEmpty else {
                return ExecutionOutcome(ok: false, error: "missing_keys", output: nil, uiChanged: false, postAx: nil)
            }
            if let refused = refusedChordError(keys, backgroundOnly: false) {
                return ExecutionOutcome(ok: false, error: refused, output: nil, uiChanged: false, postAx: nil)
            }
            (ok, err) = postHotkey(keys)

        default:
            ok = false
            err = "unsupported_action_\(cmd.kind)"
        }

        // Closed-loop post-action AX observation
        let shouldVerify = ok && (cmd.verifyAfter ?? true) && cmd.kind != "move"
        let postAx = await capturePostActionAX(forPid: nil, shouldVerify: shouldVerify, delayMs: 170)
        let uiChanged = computeUIChanged(pre: preAx, post: postAx)
        return ExecutionOutcome(ok: ok, error: err, output: nil, uiChanged: uiChanged, postAx: postAx)
    }

    // MARK: - Background Mode (AX-First + CGEventPostToPid, Zero Pointer Steal)

    private func executeInBackground(
        _ cmd: ActionCommandPayload,
        isStillValid: () -> Bool,
        onPointerPreview: ((CGPoint, String?, Bool) -> Void)?
    ) async -> ExecutionOutcome {
        switch cmd.kind {
        case "wait":
            let ms = max(0, min(cmd.ms ?? 250, 10_000))
            try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
            let valid = isStillValid()
            return ExecutionOutcome(ok: valid, error: valid ? nil : "interrupted", output: nil, uiChanged: false, postAx: nil)

        case "clipboard_read":
            let text = await MainActor.run { NSPasteboard.general.string(forType: .string) ?? "" }
            return ExecutionOutcome(ok: true, error: nil, output: text, uiChanged: false, postAx: nil)

        case "clipboard_write":
            let text = cmd.text ?? ""
            await MainActor.run {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
            }
            return ExecutionOutcome(ok: true, error: nil, output: "copied_\(text.count)_chars", uiChanged: false, postAx: nil)

        case "open_app":
            guard let appName = cmd.appName, !appName.isEmpty else {
                return ExecutionOutcome(ok: false, error: "missing_app_name", output: nil, uiChanged: false, postAx: nil)
            }
            let (ok, err, pid) = await ApplicationResolver.openInBackground(named: appName)
            if let pid { lastTargetPid = pid }
            let postAx = await capturePostActionAX(forPid: pid, shouldVerify: ok && (cmd.verifyAfter ?? true), delayMs: 260)
            return ExecutionOutcome(ok: ok, error: err, output: pid.map { "bg_open:pid=\($0)" }, uiChanged: ok, postAx: postAx)

        case "open_url":
            guard let rawUrl = cmd.url, let url = URL(string: rawUrl) else {
                return ExecutionOutcome(ok: false, error: "invalid_url", output: nil, uiChanged: false, postAx: nil)
            }
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            do {
                let app = try await NSWorkspace.shared.open(url, configuration: cfg)
                lastTargetPid = app.processIdentifier
                let postAx = await capturePostActionAX(forPid: app.processIdentifier, shouldVerify: cmd.verifyAfter ?? true, delayMs: 260)
                return ExecutionOutcome(ok: true, error: nil, output: "bg_open_url", uiChanged: true, postAx: postAx)
            } catch {
                return ExecutionOutcome(ok: false, error: error.localizedDescription, output: nil, uiChanged: false, postAx: nil)
            }

        case "applescript":
            guard let script = cmd.script, !script.isEmpty else {
                return ExecutionOutcome(ok: false, error: "missing_script", output: nil, uiChanged: false, postAx: nil)
            }
            let (ok, output, err) = await runAppleScript(script)
            let postAx = await capturePostActionAX(forPid: lastTargetPid, shouldVerify: ok && (cmd.verifyAfter ?? true), delayMs: 180)
            return ExecutionOutcome(ok: ok, error: err, output: output, uiChanged: ok, postAx: postAx)

        default:
            break
        }

        guard PermissionManager.hasAccessibility() else {
            return ExecutionOutcome(ok: false, error: "accessibility_permission_required", output: nil, uiChanged: false, postAx: nil)
        }

        let targetPoint: CGPoint? = (cmd.x != nil && cmd.y != nil) ? CGPoint(x: cmd.x!, y: cmd.y!) : nil
        guard let pid = resolveBackgroundPid(requested: cmd.targetPid, at: targetPoint) else {
            return ExecutionOutcome(ok: false, error: "no_target_app", output: nil, uiChanged: false, postAx: nil)
        }
        lastTargetPid = pid

        let preAx = (cmd.verifyAfter ?? true) ? AXTreeInspector.captureWindowSnapshot(forPid: pid, maxElements: 120) : nil
        var ok = true
        var err: String? = nil
        var via = "pid-events"

        switch cmd.kind {
        case "el_press":
            guard let num = cmd.elementNum else {
                return ExecutionOutcome(ok: false, error: "missing_element_num", output: nil, uiChanged: false, postAx: nil)
            }
            let (pressed, frame) = AXTreeInspector.pressRegisteredElement(index: num)
            if pressed {
                if let frame {
                    onPointerPreview?(CGPoint(x: frame.midX, y: frame.midY), "后台 press #\(num)", true)
                }
                via = "ax-press"
            } else if let frame {
                let pt = CGPoint(x: frame.midX, y: frame.midY)
                onPointerPreview?(pt, "后台 click #\(num)", true)
                postMouseToPid(type: .leftMouseDown, at: pt, button: .left, clickCount: 1, pid: pid)
                postMouseToPid(type: .leftMouseUp, at: pt, button: .left, clickCount: 1, pid: pid)
                via = "pid-events"
            } else {
                ok = false
                err = "element_not_found:#\(num)"
            }

        case "el_focus":
            guard let num = cmd.elementNum else {
                return ExecutionOutcome(ok: false, error: "missing_element_num", output: nil, uiChanged: false, postAx: nil)
            }
            let (focused, frame) = AXTreeInspector.focusRegisteredElement(index: num)
            if focused {
                via = "ax-focus"
            } else if let frame {
                let pt = CGPoint(x: frame.midX, y: frame.midY)
                postMouseToPid(type: .leftMouseDown, at: pt, button: .left, clickCount: 1, pid: pid)
                postMouseToPid(type: .leftMouseUp, at: pt, button: .left, clickCount: 1, pid: pid)
                via = "pid-events"
            } else {
                ok = false
                err = "element_not_found:#\(num)"
            }

        case "el_type":
            guard let num = cmd.elementNum, let text = cmd.text else {
                return ExecutionOutcome(ok: false, error: "missing_el_type_args", output: nil, uiChanged: false, postAx: nil)
            }
            let (axTyped, frame) = AXTreeInspector.setRegisteredElementValue(index: num, text: text)
            if let frame {
                onPointerPreview?(CGPoint(x: frame.midX, y: frame.midY), "后台 type #\(num)", true)
            }
            if axTyped {
                via = "ax-value"
            } else {
                // Focus via AX or pid click, then send Unicode keyboard events directly to target PID
                let (focused, _) = AXTreeInspector.focusRegisteredElement(index: num)
                if !focused, let frame {
                    let pt = CGPoint(x: frame.midX, y: frame.midY)
                    postMouseToPid(type: .leftMouseDown, at: pt, button: .left, clickCount: 1, pid: pid)
                    postMouseToPid(type: .leftMouseUp, at: pt, button: .left, clickCount: 1, pid: pid)
                    try? await Task.sleep(nanoseconds: 45_000_000)
                }
                (ok, err) = await typeUnicodeToPid(text, pid: pid, isStillValid: isStillValid)
                via = "pid-unicode"
            }

        case "move":
            guard let pt = targetPoint else {
                return ExecutionOutcome(ok: false, error: "missing_xy", output: nil, uiChanged: false, postAx: nil)
            }
            onPointerPreview?(pt, "后台", false)
            postMouseToPid(type: .mouseMoved, at: pt, button: .left, clickCount: 0, pid: pid)

        case "click":
            guard let pt = targetPoint else {
                return ExecutionOutcome(ok: false, error: "missing_xy", output: nil, uiChanged: false, postAx: nil)
            }
            onPointerPreview?(pt, "后台点击", true)
            let axHit = AXTreeInspector.pressOrFocusAtPosition(pid: pid, point: pt)
            if axHit.ok {
                via = axHit.via
            } else {
                postMouseToPid(type: .leftMouseDown, at: pt, button: .left, clickCount: 1, pid: pid)
                postMouseToPid(type: .leftMouseUp, at: pt, button: .left, clickCount: 1, pid: pid)
                via = "pid-events"
            }

        case "double_click":
            guard let pt = targetPoint else {
                return ExecutionOutcome(ok: false, error: "missing_xy", output: nil, uiChanged: false, postAx: nil)
            }
            onPointerPreview?(pt, "后台双击", true)
            postMouseToPid(type: .leftMouseDown, at: pt, button: .left, clickCount: 1, pid: pid)
            postMouseToPid(type: .leftMouseUp, at: pt, button: .left, clickCount: 1, pid: pid)
            postMouseToPid(type: .leftMouseDown, at: pt, button: .left, clickCount: 2, pid: pid)
            postMouseToPid(type: .leftMouseUp, at: pt, button: .left, clickCount: 2, pid: pid)

        case "right_click":
            guard let pt = targetPoint else {
                return ExecutionOutcome(ok: false, error: "missing_xy", output: nil, uiChanged: false, postAx: nil)
            }
            onPointerPreview?(pt, "后台右键", true)
            postMouseToPid(type: .rightMouseDown, at: pt, button: .right, clickCount: 1, pid: pid)
            postMouseToPid(type: .rightMouseUp, at: pt, button: .right, clickCount: 1, pid: pid)

        case "drag":
            guard let start = targetPoint, let toX = cmd.toX, let toY = cmd.toY else {
                return ExecutionOutcome(ok: false, error: "missing_drag_coords", output: nil, uiChanged: false, postAx: nil)
            }
            let end = CGPoint(x: toX, y: toY)
            postMouseToPid(type: .leftMouseDown, at: start, button: .left, clickCount: 1, pid: pid)
            let steps = 12
            for i in 1...steps {
                guard isStillValid() else {
                    postMouseToPid(type: .leftMouseUp, at: end, button: .left, clickCount: 1, pid: pid)
                    return ExecutionOutcome(ok: false, error: "stale_epoch", output: nil, uiChanged: false, postAx: nil)
                }
                let t = easeOutCubic(CGFloat(i) / CGFloat(steps))
                let cur = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                postMouseToPid(type: .leftMouseDragged, at: cur, button: .left, clickCount: 1, pid: pid)
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            postMouseToPid(type: .leftMouseUp, at: end, button: .left, clickCount: 1, pid: pid)

        case "scroll":
            let dy = Int32(cmd.dy ?? 0)
            let dx = Int32(cmd.dx ?? 0)
            if let ev = CGEvent(scrollWheelEvent2Source: bgSource ?? source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) {
                if let pt = targetPoint {
                    ev.location = pt
                }
                tag(ev)
                ev.postToPid(pid)
            }

        case "type_text":
            guard let text = cmd.text else {
                return ExecutionOutcome(ok: false, error: "missing_text", output: nil, uiChanged: false, postAx: nil)
            }
            if AXTreeInspector.setFocusedTextValue(pid: pid, text: text) {
                via = "ax-value"
            } else {
                (ok, err) = await typeUnicodeToPid(text, pid: pid, isStillValid: isStillValid)
                via = "pid-unicode"
            }

        case "hotkey":
            guard let keys = cmd.keys, !keys.isEmpty else {
                return ExecutionOutcome(ok: false, error: "missing_keys", output: nil, uiChanged: false, postAx: nil)
            }
            if let refused = refusedChordError(keys, backgroundOnly: true) {
                return ExecutionOutcome(ok: false, error: refused, output: nil, uiChanged: false, postAx: nil)
            }
            if keys.count == 1, AXTreeInspector.confirmOrCancelFocused(pid: pid, key: keys[0]) {
                via = "ax-confirm"
            } else {
                (ok, err) = postHotkey(keys, targetPid: pid)
                via = "pid-events"
            }

        default:
            ok = false
            err = "unsupported_action_\(cmd.kind)"
        }

        let shouldVerify = ok && (cmd.verifyAfter ?? true) && cmd.kind != "move"
        let postAx = await capturePostActionAX(forPid: pid, shouldVerify: shouldVerify, delayMs: 170)
        let uiChanged = computeUIChanged(pre: preAx, post: postAx)
        return ExecutionOutcome(ok: ok, error: err, output: "\(via):pid=\(pid)", uiChanged: uiChanged, postAx: postAx)
    }

    private func resolveBackgroundPid(requested: Int32?, at point: CGPoint?) -> pid_t? {
        if let req = requested, req > 0, req != ownPid,
           let app = NSRunningApplication(processIdentifier: req), !app.isTerminated {
            return req
        }
        if let p = point, let hitPid = ownerPidAt(point: p), hitPid != ownPid {
            return hitPid
        }
        if let last = lastTargetPid, last > 0, last != ownPid,
           let app = NSRunningApplication(processIdentifier: last), !app.isTerminated {
            return last
        }
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != ownPid {
            return front.processIdentifier
        }
        return nil
    }

    private func ownerPidAt(point: CGPoint) -> pid_t? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for w in info {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                  pid != ownPid,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else {
                continue
            }
            let rect = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if rect.contains(point) {
                return pid
            }
        }
        return nil
    }

    private func windowID(pid: pid_t, at point: CGPoint) -> CGWindowID? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var fallback: CGWindowID?
        for w in info {
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let wid = w[kCGWindowNumber as String] as? CGWindowID,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else {
                continue
            }
            let rect = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if rect.contains(point) {
                return wid
            }
            if fallback == nil {
                fallback = wid
            }
        }
        return fallback
    }

    private func postMouseToPid(
        type: CGEventType,
        at point: CGPoint,
        button: CGMouseButton,
        clickCount: Int64,
        pid: pid_t
    ) {
        guard let ev = CGEvent(
            mouseEventSource: bgSource ?? source,
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: button
        ) else {
            return
        }
        if clickCount > 0 {
            ev.setIntegerValueField(.mouseEventClickState, value: clickCount)
        }
        if let wid = windowID(pid: pid, at: point) {
            ev.setIntegerValueField(Self.windowUnderPointerField, value: Int64(wid))
            ev.setIntegerValueField(Self.windowThatCanHandleField, value: Int64(wid))
        }
        tag(ev)
        ev.postToPid(pid)
    }

    private func typeUnicodeToPid(_ text: String, pid: pid_t, isStillValid: () -> Bool) async -> (Bool, String?) {
        let units = Array(text.utf16)
        guard !units.isEmpty else { return (true, nil) }
        // Post in safe <=20 UTF-16 chunks directly to PID (handles Chinese/CJK cleanly without clipboard)
        let chunkSize = 16
        var idx = 0
        while idx < units.count {
            guard isStillValid() else { return (false, "stale_epoch") }
            let end = min(idx + chunkSize, units.count)
            let slice = Array(units[idx..<end])
            for isDown in [true, false] {
                guard let ev = CGEvent(keyboardEventSource: bgSource ?? source, virtualKey: 0, keyDown: isDown) else {
                    return (false, "cgevent_unicode_failed")
                }
                slice.withUnsafeBufferPointer { buf in
                    ev.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
                }
                tag(ev)
                ev.postToPid(pid)
            }
            idx = end
            try? await Task.sleep(nanoseconds: 6_000_000)
        }
        return (true, nil)
    }

    private func refusedChordError(_ keys: [String], backgroundOnly: Bool) -> String? {
        let norm: Set<String> = Set(keys.map { raw in
            let k = raw.lowercased().trimmingCharacters(in: .whitespaces)
            switch k {
            case "command", "meta", "super": return "cmd"
            case "alt", "opt": return "option"
            case "ctrl": return "control"
            case "esc": return "escape"
            default: return k
            }
        })
        if Self.sessionChords.contains(norm) {
            return "refused_system_session_chord"
        }
        if backgroundOnly && Self.backgroundBlockedChords.contains(norm) {
            return "refused_system_chord_in_background_mode"
        }
        return nil
    }

    // MARK: - Smooth Glide & IME-Safe Typing (Act / Drive Mode)

    private func smoothGlideCursor(to target: CGPoint, isStillValid: () -> Bool) async -> Bool {
        let current = CGEvent(source: nil)?.location ?? target
        let dist = hypot(target.x - current.x, target.y - current.y)
        if dist < 12 {
            postMouse(type: .mouseMoved, at: target, button: .left)
            return true
        }

        let steps = min(14, max(4, Int(dist / 85.0)))
        for i in 1...steps {
            guard isStillValid() else { return false }
            let t = easeOutCubic(CGFloat(i) / CGFloat(steps))
            let pt = CGPoint(
                x: current.x + (target.x - current.x) * t,
                y: current.y + (target.y - current.y) * t
            )
            postMouse(type: .mouseMoved, at: pt, button: .left)
            try? await Task.sleep(nanoseconds: 7_000_000)
        }
        return isStillValid()
    }

    private func easeOutCubic(_ t: CGFloat) -> CGFloat {
        let u = 1.0 - t
        return 1.0 - u * u * u
    }

    /// Saves existing clipboard, pastes text cleanly via Cmd+V (bypassing Chinese/CJK IME bugs), then restores clipboard.
    private func pasteViaClipboardPreservingContents(_ text: String, isStillValid: () -> Bool) async -> (Bool, String?) {
        guard isStillValid() else { return (false, "stale_epoch") }
        let savedItems: [[(NSPasteboard.PasteboardType, Data)]] = await MainActor.run {
            let pb = NSPasteboard.general
            let backup: [[(NSPasteboard.PasteboardType, Data)]] = (pb.pasteboardItems ?? []).map { item in
                item.types.compactMap { type in
                    guard let data = item.data(forType: type) else { return nil }
                    return (type, data)
                }
            }
            pb.clearContents()
            pb.setString(text, forType: .string)
            return backup
        }

        try? await Task.sleep(nanoseconds: 25_000_000)
        guard isStillValid() else { return (false, "stale_epoch") }
        let (ok, err) = postHotkey(["cmd", "v"])

        // Restore original clipboard asynchronously after target app reads pasteboard
        Task {
            try? await Task.sleep(nanoseconds: 160_000_000)
            await MainActor.run {
                let pb = NSPasteboard.general
                pb.clearContents()
                if !savedItems.isEmpty {
                    let restored: [NSPasteboardItem] = savedItems.map { pairs in
                        let item = NSPasteboardItem()
                        for (type, data) in pairs {
                            item.setData(data, forType: type)
                        }
                        return item
                    }
                    pb.writeObjects(restored)
                }
            }
        }

        return (ok, err)
    }

    private func typeASCIIUnicode(_ text: String, isStillValid: () -> Bool) async -> (Bool, String?) {
        for scalar in text.utf16 {
            guard isStillValid() else { return (false, "stale_epoch") }
            var ch = scalar
            if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
                down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &ch)
                up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &ch)
                tag(down)
                tag(up)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return (true, nil)
    }

    private func capturePostActionAX(forPid pid: pid_t?, shouldVerify: Bool, delayMs: UInt64) async -> AXWindowSnapshot? {
        guard shouldVerify else { return nil }
        try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
        return AXTreeInspector.captureWindowSnapshot(forPid: pid, maxElements: 160)
    }

    private func computeUIChanged(pre: AXWindowSnapshot?, post: AXWindowSnapshot?) -> Bool {
        guard let pre, let post else { return true }
        if pre.bundleId != post.bundleId || pre.windowTitle != post.windowTitle {
            return true
        }
        if pre.elements.count != post.elements.count {
            return true
        }
        return pre.elements.prefix(20) != post.elements.prefix(20)
    }

    // MARK: - Low-Level CGEvent & Hybrid Helpers

    private func postMouse(type: CGEventType, at point: CGPoint, button: CGMouseButton, clickCount: Int64 = 1) {
        guard let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else {
            return
        }
        ev.setIntegerValueField(.mouseEventClickState, value: clickCount)
        tag(ev)
        ev.post(tap: .cghidEventTap)
    }

    private func postHotkey(_ keys: [String], targetPid: pid_t? = nil) -> (Bool, String?) {
        var flags: CGEventFlags = []
        var mainKeyCode: CGKeyCode?

        for raw in keys {
            let k = raw.lowercased().trimmingCharacters(in: .whitespaces)
            switch k {
            case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "alt", "option", "opt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default:
                mainKeyCode = keyCodeFor(k)
            }
        }

        guard let keyCode = mainKeyCode else {
            return (false, "unknown_key_\(keys.joined(separator: "+"))")
        }

        let eventSrc = (targetPid != nil ? bgSource : source) ?? source
        if let down = CGEvent(keyboardEventSource: eventSrc, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: eventSrc, virtualKey: keyCode, keyDown: false) {
            down.flags = flags
            up.flags = flags
            tag(down)
            tag(up)
            if let pid = targetPid {
                down.postToPid(pid)
                up.postToPid(pid)
            } else {
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            return (true, nil)
        }
        return (false, "cgevent_failed")
    }

    private func runAppleScript(_ script: String) async -> (Bool, String?, String?) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                proc.arguments = ["-e", script]
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let outStr = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let errStr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if proc.terminationStatus == 0 {
                        continuation.resume(returning: (true, outStr, nil))
                    } else {
                        continuation.resume(returning: (false, outStr, errStr ?? "applescript_failed"))
                    }
                } catch {
                    continuation.resume(returning: (false, nil, error.localizedDescription))
                }
            }
        }
    }

    private func tag(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMagic)
    }

    private func keyCodeFor(_ key: String) -> CGKeyCode? {
        let map: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D,
            "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H,
            "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P,
            "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
            "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
            "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7,
            "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab,
            "space": kVK_Space, "delete": kVK_Delete, "backspace": kVK_Delete,
            "escape": kVK_Escape, "esc": kVK_Escape,
            "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
            "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
            "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
            "/": kVK_ANSI_Slash, ".": kVK_ANSI_Period, ",": kVK_ANSI_Comma, ";": kVK_ANSI_Semicolon
        ]
        return map[key].map { CGKeyCode($0) }
    }
}
