import SwiftUI
import AppKit

struct RippleEffect: Identifiable, Equatable {
    let id: String
    let point: CGPoint // global top-left CG coords
    let color: Color
    let createdAt: Date
}

@MainActor
final class OverlayStore: ObservableObject {
    @Published var items: [OverlayItem] = []
    @Published var virtualCursor: CGPoint? = nil // global top-left CG coords
    @Published var virtualCursorLabel: String? = nil
    @Published var ripples: [RippleEffect] = []
    @Published var pendingConfirm: ConfirmRequestPayload? = nil
    @Published var pendingAppAuth: AppAuthRequestPayload? = nil
    @Published var edgeState: String = "idle" // idle | watching | guiding | acting | confirming

    private var expiryTasks: [String: Task<Void, Never>] = [:]
    var onConfirmDecision: ((String, Bool) -> Void)?
    var onAppAuthDecision: ((String, String) -> Void)?

    func applyDraw(_ payload: OverlayDrawPayload) {
        if let edge = payload.edgeState {
            withAnimation(.easeInOut(duration: 0.35)) {
                edgeState = edge
            }
        }
        if payload.replace == true {
            clearAll(keepConfirm: true)
        }
        for item in payload.items {
            switch item.kind {
            case .cursor:
                withAnimation(.spring(response: 0.22, dampingFraction: 0.84)) {
                    virtualCursor = CGPoint(x: item.x, y: item.y)
                    virtualCursorLabel = item.label
                }
                scheduleCursorFade(ttlMs: item.ttlMs ?? 2500)
            case .ripple:
                triggerRipple(at: CGPoint(x: item.x, y: item.y), color: SkyTheme.color(for: item.color))
            default:
                if let idx = items.firstIndex(where: { $0.id == item.id }) {
                    items[idx] = item
                } else {
                    items.append(item)
                }
                if let ttl = item.ttlMs, ttl > 0 {
                    scheduleExpiry(id: item.id, ttlMs: ttl)
                }
            }
        }
    }

    func showVirtualPointer(at point: CGPoint, label: String? = nil, ripple: Bool = false) {
        withAnimation(.spring(response: 0.16, dampingFraction: 0.86)) {
            virtualCursor = point
            virtualCursorLabel = label
        }
        if ripple {
            triggerRipple(at: point, color: SkyTheme.sky)
        }
        scheduleCursorFade(ttlMs: 1800)
    }

    func triggerRipple(at point: CGPoint, color: Color = SkyTheme.sky) {
        let id = UUID().uuidString
        ripples.append(RippleEffect(id: id, point: point, color: color, createdAt: Date()))
        Task {
            try? await Task.sleep(nanoseconds: 650_000_000)
            ripples.removeAll { $0.id == id }
        }
    }

    func clear(ids: [String]?) {
        if let ids {
            let idSet = Set(ids)
            items.removeAll { idSet.contains($0.id) }
            for id in ids {
                expiryTasks[id]?.cancel()
                expiryTasks.removeValue(forKey: id)
            }
        } else {
            clearAll(keepConfirm: false)
        }
    }

    func clearAll(keepConfirm: Bool = false) {
        items.removeAll()
        virtualCursor = nil
        virtualCursorLabel = nil
        for (_, task) in expiryTasks {
            task.cancel()
        }
        expiryTasks.removeAll()
        if !keepConfirm {
            pendingConfirm = nil
            pendingAppAuth = nil
        }
    }

    func showConfirm(_ req: ConfirmRequestPayload) {
        pendingConfirm = req
        withAnimation(.easeInOut(duration: 0.25)) {
            edgeState = "confirming"
        }
    }

    func resolveConfirm(approved: Bool) {
        guard let req = pendingConfirm else { return }
        pendingConfirm = nil
        edgeState = approved ? "acting" : "idle"
        onConfirmDecision?(req.confirmId, approved)
    }

    func showAppAuth(_ req: AppAuthRequestPayload) {
        pendingAppAuth = req
        withAnimation(.easeInOut(duration: 0.25)) {
            edgeState = "confirming"
        }
    }

    func resolveAppAuth(decision: String) {
        guard let req = pendingAppAuth else { return }
        pendingAppAuth = nil
        edgeState = (decision == "allow_once" || decision == "always_allow") ? "acting" : "idle"
        onAppAuthDecision?(req.authId, decision)
    }

    private func scheduleExpiry(id: String, ttlMs: Int) {
        expiryTasks[id]?.cancel()
        expiryTasks[id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(ttlMs) * 1_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.items.removeAll { $0.id == id }
                self?.expiryTasks.removeValue(forKey: id)
            }
        }
    }

    private func scheduleCursorFade(ttlMs: Int) {
        expiryTasks["__cursor__"]?.cancel()
        expiryTasks["__cursor__"] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(ttlMs) * 1_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeOut(duration: 0.25)) {
                    self?.virtualCursor = nil
                    self?.virtualCursorLabel = nil
                }
            }
        }
    }
}

// MARK: - Multi-Display Overlay Coordinator

@MainActor
final class OverlayWindowController {
    private var panels: [(displayID: UInt32, cgRect: CGRect, panel: NSPanel)] = []
    private let store: OverlayStore
    private var screenObserver: NSObjectProtocol?

    init(store: OverlayStore) {
        self.store = store
        rebuildPanels()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.rebuildPanels()
            }
        }
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    func rebuildPanels() {
        for entry in panels {
            entry.panel.orderOut(nil)
        }
        panels.removeAll()

        let displays = DisplayTopology.allDisplays()
        for entry in displays {
            let panel = KeyablePanel(
                contentRect: entry.screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.title = "SkywatchOverlay-\(entry.descriptor.id)"

            let hosting = NSHostingView(
                rootView: OverlayCanvasView(
                    store: store,
                    displayRect: entry.cgRect,
                    isPrimaryDisplay: entry.descriptor.isPrimary
                )
            )
            hosting.frame = NSRect(origin: .zero, size: entry.screen.frame.size)
            hosting.autoresizingMask = [.width, .height]
            panel.contentView = hosting
            panel.setFrame(entry.screen.frame, display: true)
            panel.orderFrontRegardless()

            panels.append((entry.descriptor.id, entry.cgRect, panel))
        }
    }

    func setInteractive(_ interactive: Bool, for targetRect: WireRect? = nil) {
        for entry in panels {
            if !interactive {
                entry.panel.ignoresMouseEvents = true
                continue
            }
            let shouldActivate: Bool
            if let t = targetRect {
                let pt = CGPoint(x: t.x + t.w / 2, y: t.y + t.h / 2)
                shouldActivate = entry.cgRect.contains(pt)
            } else {
                shouldActivate = entry.displayID == CGMainDisplayID()
            }
            entry.panel.ignoresMouseEvents = !shouldActivate
            if shouldActivate {
                entry.panel.orderFrontRegardless()
            }
        }
    }
}
