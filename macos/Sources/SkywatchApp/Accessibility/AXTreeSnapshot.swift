import Foundation
import AppKit
import ApplicationServices

enum AXTreeInspector {
    private static let usefulRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXLink", "AXMenuItem",
        "AXMenuButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton",
        "AXComboBox", "AXTab", "AXTabGroup", "AXSlider", "AXStaticText",
        "AXCell", "AXRow", "AXOutlineRow", "AXToolbar", "AXImage",
        "AXIncrementor", "AXSegmentedControl", "AXDisclosureTriangle"
    ]

    private static let registryLock = NSLock()
    private static var liveElementRegistry: [Int: AXUIElement] = [:]

    /// Directly invokes AXPress on numbered element #N from the latest snapshot.
    static func pressRegisteredElement(index: Int) -> (ok: Bool, frame: CGRect?) {
        guard let elem = registeredElement(index: index) else { return (false, nil) }
        let frame = copyFrame(elem)
        let ok = AXUIElementPerformAction(elem, kAXPressAction as CFString) == .success
        return (ok, frame)
    }

    /// Directly focuses numbered element #N from the latest snapshot.
    static func focusRegisteredElement(index: Int) -> (ok: Bool, frame: CGRect?) {
        guard let elem = registeredElement(index: index) else { return (false, nil) }
        let frame = copyFrame(elem)
        let ok = AXUIElementSetAttributeValue(elem, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
        return (ok, frame)
    }

    /// Inserts or sets text on numbered element #N purely via AX (zero focus steal, zero clipboard touch).
    static func setRegisteredElementValue(index: Int, text: String) -> (ok: Bool, frame: CGRect?) {
        guard let elem = registeredElement(index: index) else { return (false, nil) }
        let frame = copyFrame(elem)
        _ = AXUIElementSetAttributeValue(elem, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let ok = setTextOnElement(elem, text: text)
        return (ok, frame)
    }

    /// Inserts or sets text on the currently focused AX text element inside a target PID.
    static func setFocusedTextValue(pid: pid_t, text: String) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let appEl = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let ref = focusedRef else {
            return false
        }
        let elem = ref as! AXUIElement
        return setTextOnElement(elem, text: text)
    }

    /// Performs AXPress or focuses a text field at global Quartz coordinates inside a target PID.
    static func pressOrFocusAtPosition(pid: pid_t, point: CGPoint) -> (ok: Bool, via: String) {
        guard AXIsProcessTrusted() else { return (false, "none") }
        let appEl = AXUIElementCreateApplication(pid)
        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(appEl, Float(point.x), Float(point.y), &hitRef) == .success,
              var elem = hitRef else {
            return (false, "none")
        }

        let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]
        let pressRoles: Set<String> = [
            "AXButton", "AXLink", "AXMenuItem", "AXMenuButton", "AXCheckBox",
            "AXRadioButton", "AXPopUpButton", "AXTab", "AXDisclosureTriangle", "AXCell", "AXRow"
        ]

        for _ in 0..<4 {
            let role = copyString(elem, kAXRoleAttribute) ?? ""
            if textRoles.contains(role) {
                if AXUIElementSetAttributeValue(elem, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success {
                    return (true, "ax-focus")
                }
            }
            if pressRoles.contains(role),
               AXUIElementPerformAction(elem, kAXPressAction as CFString) == .success {
                return (true, "ax-press")
            }
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(elem, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parent = parentRef else {
                break
            }
            elem = (parent as! AXUIElement)
        }
        return (false, "none")
    }

    /// Attempts native AXConfirm / AXCancel on the focused element of a background app.
    static func confirmOrCancelFocused(pid: pid_t, key: String) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let action: String
        switch key.lowercased() {
        case "return", "enter": action = kAXConfirmAction
        case "escape", "esc": action = kAXCancelAction
        default: return false
        }
        let appEl = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let ref = focusedRef else {
            return false
        }
        let elem = ref as! AXUIElement
        var actionsRef: CFArray?
        guard AXUIElementCopyActionNames(elem, &actionsRef) == .success,
              let actions = actionsRef as? [String],
              actions.contains(action) else {
            return false
        }
        return AXUIElementPerformAction(elem, action as CFString) == .success
    }

    private static func setTextOnElement(_ elem: AXUIElement, text: String) -> Bool {
        let subrole = copyString(elem, kAXSubroleAttribute) ?? ""
        if subrole == "AXSecureTextField" {
            return false
        }
        let before = copyRawValue(elem) ?? ""

        // 1. Prefer kAXSelectedTextAttribute (inserts at caret without clobbering existing content)
        var selSettable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(elem, kAXSelectedTextAttribute as CFString, &selSettable) == .success,
           selSettable.boolValue,
           AXUIElementSetAttributeValue(elem, kAXSelectedTextAttribute as CFString, text as CFString) == .success {
            if let after = copyRawValue(elem), after != before, after.contains(text) {
                return true
            }
        }

        // 2. Fallback to kAXValueAttribute (drop empty Chromium/Electron "\n" sentinel)
        var valSettable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(elem, kAXValueAttribute as CFString, &valSettable) == .success,
           valSettable.boolValue {
            let nextValue = (before == "\n" || before == "\r\n") && !text.hasPrefix("\n") ? text : (before + text)
            if AXUIElementSetAttributeValue(elem, kAXValueAttribute as CFString, nextValue as CFString) == .success {
                if let after = copyRawValue(elem), after.contains(text) {
                    return true
                }
            }
        }
        return false
    }

    private static func copyRawValue(_ elem: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, kAXValueAttribute as CFString, &ref) == .success,
              let str = ref as? String else {
            return nil
        }
        return str
    }

    static func registeredElementFrame(index: Int) -> CGRect? {
        guard let elem = registeredElement(index: index) else { return nil }
        return copyFrame(elem)
    }

    private static func registeredElement(index: Int) -> AXUIElement? {
        registryLock.lock()
        defer { registryLock.unlock() }
        return liveElementRegistry[index]
    }

    static func captureActiveWindowSnapshot(maxElements: Int = 140, maxDepth: Int = 11) -> AXWindowSnapshot? {
        captureWindowSnapshot(forPid: nil, maxElements: maxElements, maxDepth: maxDepth)
    }

    static func captureWindowSnapshot(forPid targetPid: pid_t?, maxElements: Int = 140, maxDepth: Int = 11) -> AXWindowSnapshot? {
        guard AXIsProcessTrusted() else { return nil }
        let myPid = ProcessInfo.processInfo.processIdentifier
        let app: NSRunningApplication?
        if let pid = targetPid, pid > 0, pid != myPid,
           let targetApp = NSRunningApplication(processIdentifier: pid),
           !targetApp.isTerminated {
            app = targetApp
        } else if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != myPid {
            app = front
        } else {
            app = nil
        }
        guard let app else { return nil }

        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        var targetWindow: AXUIElement?

        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, attr as CFString, &ref) == .success, let ref {
                targetWindow = (ref as! AXUIElement)
                break
            }
        }
        if targetWindow == nil {
            var windowsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let windows = windowsRef as? [AXUIElement],
               let first = windows.first {
                targetWindow = first
            }
        }

        guard let window = targetWindow else { return nil }
        let windowTitle = copyString(window, kAXTitleAttribute) ?? ""
        let windowFrame = copyFrame(window).map { WireRect($0) }

        var results: [AXElementNode] = []
        var newRegistry: [Int: AXUIElement] = [:]
        var queue: [(AXUIElement, Int, String?)] = [(window, 0, nil)]
        var visitedCount = 0
        let maxVisited = 1500

        while !queue.isEmpty && results.count < maxElements && visitedCount < maxVisited {
            let (elem, depth, ancestorLabel) = queue.removeFirst()
            visitedCount += 1

            let role = copyString(elem, kAXRoleAttribute) ?? "AXUnknown"
            let subrole = copyString(elem, kAXSubroleAttribute)
            let title = copyString(elem, kAXTitleAttribute)
            let desc = copyString(elem, kAXDescriptionAttribute)
            let placeholder = copyString(elem, kAXPlaceholderValueAttribute)
            let help = copyString(elem, kAXHelpAttribute)
            let enabled = copyBool(elem, kAXEnabledAttribute) ?? true

            let isSecure = subrole == "AXSecureTextField"
            let rawValue: String? = isSecure ? "[REDACTED_PASSWORD]" : copyShortValue(elem)

            let bestDesc = desc ?? placeholder ?? help
            let nextAncestor = title ?? bestDesc ?? ancestorLabel

            if depth > 0, let frame = copyFrame(elem), frame.width >= 4, frame.height >= 4 {
                let hasText = !(title?.isEmpty ?? true) || !(bestDesc?.isEmpty ?? true) || !(rawValue?.isEmpty ?? true)
                let isInteractive = role == "AXTextField" || role == "AXTextArea" || role == "AXSearchField" || role == "AXButton" || role == "AXLink" || role == "AXTab"
                if usefulRoles.contains(role) && (hasText || isInteractive) {
                    let num = results.count + 1 // 1-based #N numbering!
                    newRegistry[num] = elem
                    results.append(
                        AXElementNode(
                            id: "#\(num)",
                            num: num,
                            role: role,
                            subrole: subrole,
                            title: title?.prefix(100).description,
                            description: bestDesc?.prefix(100).description,
                            value: rawValue?.prefix(100).description,
                            ancestor: hasText ? nil : ancestorLabel?.prefix(60).description,
                            frame: WireRect(frame),
                            enabled: enabled
                        )
                    )
                }
            }

            if depth < maxDepth {
                var childrenRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(elem, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                   let children = childrenRef as? [AXUIElement] {
                    for child in children.prefix(72) {
                        queue.append((child, depth + 1, nextAncestor))
                    }
                }
            }
        }

        registryLock.lock()
        liveElementRegistry = newRegistry
        registryLock.unlock()

        return AXWindowSnapshot(
            appName: app.localizedName ?? "Unknown",
            bundleId: app.bundleIdentifier ?? "",
            pid: app.processIdentifier,
            windowTitle: windowTitle,
            windowFrame: windowFrame,
            elements: results
        )
    }

    static func focusedSecureFieldRects() -> [CGRect] {
        guard AXIsProcessTrusted() else { return [] }
        var rects: [CGRect] = []
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let ref = focusedRef {
            let elem = ref as! AXUIElement
            let subrole = copyString(elem, kAXSubroleAttribute) ?? ""
            let title = (copyString(elem, kAXTitleAttribute) ?? "").lowercased()
            let desc = (copyString(elem, kAXDescriptionAttribute) ?? "").lowercased()
            if subrole == "AXSecureTextField" || title.contains("password") || desc.contains("password") {
                if let frame = copyFrame(elem), frame.width > 0, frame.height > 0 {
                    rects.append(frame.insetBy(dx: -4, dy: -4))
                }
            }
        }
        return rects
    }

    // MARK: - Helpers

    private static func copyString(_ elem: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, attr as CFString, &ref) == .success, let ref else {
            return nil
        }
        if let str = ref as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    private static func copyShortValue(_ elem: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, kAXValueAttribute as CFString, &ref) == .success, let ref else {
            return nil
        }
        if let str = ref as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let num = ref as? NSNumber {
            return num.stringValue
        }
        return nil
    }

    private static func copyBool(_ elem: AXUIElement, _ attr: String) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, attr as CFString, &ref) == .success, let num = ref as? NSNumber else {
            return nil
        }
        return num.boolValue
    }

    private static func copyFrame(_ elem: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(elem, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(elem, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef,
              let sizeVal = sizeRef else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(posVal as! AXValue, .cgPoint, &point)
        AXValueGetValue(sizeVal as! AXValue, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }
}
