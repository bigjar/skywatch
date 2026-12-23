import Foundation
import AppKit
import SwiftUI

@MainActor
final class AppController: ObservableObject {
    let hudVM = HUDViewModel()
    let overlayStore = OverlayStore()

    private let overlayController: OverlayWindowController
    private let hudController: HUDWindowController
    private let brainProcess = BrainProcessManager()
    private let brainClient: BrainClient
    private let screenStreamer = ScreenStreamer()
    private let audioIO = AudioIO()
    private let inputExecutor = InputExecutor()
    private let safetyMonitor = SafetyMonitor()
    private var hotKey: GlobalHotKey?
    private var axTimer: Timer?
    private var permissionTimer: Timer?

    private var currentEpoch: Int = 1
    private let decoder = JSONDecoder()

    init() {
        let port = Int(ProcessInfo.processInfo.environment["SKYWATCH_PORT"] ?? "8765") ?? 8765
        let token = ProcessInfo.processInfo.environment["SKYWATCH_TOKEN"] ?? UUID().uuidString.replacingOccurrences(of: "-", with: "")

        self.overlayController = OverlayWindowController(store: overlayStore)
        self.hudController = HUDWindowController(viewModel: hudVM)
        self.brainClient = BrainClient(port: port, token: token)

        wireCallbacks()
        refreshPermissions()

        brainProcess.startIfNeeded(port: port, token: token)
        brainClient.start()
        safetyMonitor.start()

        hotKey = GlobalHotKey { [weak self] in
            self?.hudController.toggle()
        }

        hudController.show()

        // Periodically refresh permissions and active window AX snapshot
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshPermissions()
            }
        }

        axTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pushAXSnapshotIfNeeded()
            }
        }
    }

    func toggleHUD() {
        hudController.toggle()
    }

    func shutdown() {
        axTimer?.invalidate()
        permissionTimer?.invalidate()
        safetyMonitor.stop()
        audioIO.shutdown()
        Task { await screenStreamer.stop() }
        brainClient.stop()
        brainProcess.stop()
    }

    // MARK: - Wiring

    private func wireCallbacks() {
        hudVM.onSubmitText = { [weak self] text in
            guard let self else { return }
            self.currentEpoch += 1
            self.audioIO.flushPlayback()
            self.overlayStore.clearAll(keepConfirm: false)
            self.overlayController.setInteractive(false)
            self.hudVM.transcript = text
            self.hudVM.state = "thinking"
            self.pushAXSnapshotIfNeeded(force: true)
            self.brainClient.sendEnvelope(
                type: "user.text",
                epochId: self.currentEpoch,
                payload: UserTextPayload(text: text)
            )
        }

        hudVM.onInterrupt = { [weak self] in
            self?.triggerInterrupt(reason: "hud_stop")
        }

        hudVM.onConfigChanged = { [weak self] in
            self?.applyConfigChange()
        }

        hudVM.onRequestPermissions = { [weak self] kind in
            switch kind {
            case .screenRecording:
                PermissionManager.requestScreenRecording()
            case .accessibility:
                PermissionManager.requestAccessibility()
            case .microphone:
                PermissionManager.requestMicrophone { _ in
                    self?.refreshPermissions()
                }
            }
        }

        hudVM.onTestOverlay = { [weak self] in
            self?.runDemoOverlay()
        }

        overlayStore.onConfirmDecision = { [weak self] confirmId, approved in
            guard let self else { return }
            self.overlayController.setInteractive(false)
            self.brainClient.sendEnvelope(
                type: "confirm.decision",
                epochId: self.currentEpoch,
                payload: ConfirmDecisionPayload(confirmId: confirmId, approved: approved)
            )
            if !approved {
                self.hudVM.state = "paused"
                self.hudVM.statusMessage = "Action cancelled by user."
            }
        }

        safetyMonitor.onInterrupt = { [weak self] reason in
            self?.triggerInterrupt(reason: reason)
        }

        screenStreamer.onFrameJPEG = { [weak self] jpeg in
            guard let self else { return }
            Task { @MainActor in
                guard self.hudVM.screenEnabled, self.hudVM.isConnected else { return }
                let packet = BinaryFraming.encode(type: .screenJPEG, epochId: self.currentEpoch, payload: jpeg)
                self.brainClient.sendBinary(packet)
            }
        }

        audioIO.onMicPCM16 = { [weak self] pcm in
            guard let self else { return }
            Task { @MainActor in
                guard self.hudVM.micEnabled, self.hudVM.isConnected else { return }
                let packet = BinaryFraming.encode(type: .micPCM16, epochId: self.currentEpoch, payload: pcm)
                self.brainClient.sendBinary(packet)
            }
        }

        brainClient.onConnect = { [weak self] in
            Task { @MainActor in
                self?.handleConnected()
            }
        }

        brainClient.onDisconnect = { [weak self] _ in
            Task { @MainActor in
                self?.hudVM.isConnected = false
                self?.hudVM.state = "idle"
                self?.hudVM.statusMessage = "Reconnecting to Brain..."
                self?.safetyMonitor.isAgentActing = false
            }
        }

        brainClient.onTextMessage = { [weak self] text in
            Task { @MainActor in
                self?.handleTextMessage(text)
            }
        }

        brainClient.onBinaryFrame = { [weak self] frameType, _, epochId, payload in
            Task { @MainActor in
                guard let self else { return }
                if frameType == .agentPCM16, epochId >= self.currentEpoch {
                    self.audioIO.enqueueAgentPCM16(payload)
                }
            }
        }
    }

    private func handleConnected() {
        hudVM.isConnected = true
        hudVM.statusMessage = "Connected to Skywatch Brain"

        let screen = NSScreen.main
        let size = screen?.frame.size ?? CGSize(width: 1440, height: 900)
        let scale = screen?.backingScaleFactor ?? 2.0
        let hello = SessionHelloPayload(
            screen: ScreenGeometry(width: Double(size.width), height: Double(size.height), scale: Double(scale)),
            provider: hudVM.provider.rawValue,
            mode: hudVM.mode.rawValue,
            pacing: hudVM.pacing.rawValue
        )
        brainClient.sendEnvelope(type: "session.hello", epochId: currentEpoch, payload: hello)

        if hudVM.screenEnabled {
            Task { await screenStreamer.start() }
        }
        if hudVM.micEnabled {
            audioIO.startMic()
        }
        pushAXSnapshotIfNeeded(force: true)
    }

    private func applyConfigChange() {
        if hudVM.screenEnabled {
            Task { await screenStreamer.start() }
        } else {
            Task { await screenStreamer.stop() }
        }

        if hudVM.micEnabled {
            audioIO.startMic()
        } else {
            audioIO.stopMic()
        }

        let cfg = UIConfigPayload(
            provider: hudVM.provider.rawValue,
            mode: hudVM.mode.rawValue,
            pacing: hudVM.pacing.rawValue,
            micEnabled: hudVM.micEnabled,
            screenEnabled: hudVM.screenEnabled
        )
        brainClient.sendEnvelope(type: "ui.config", epochId: currentEpoch, payload: cfg)
    }

    private func triggerInterrupt(reason: String) {
        currentEpoch += 1
        safetyMonitor.isAgentActing = false
        audioIO.flushPlayback()
        overlayStore.clearAll(keepConfirm: false)
        overlayController.setInteractive(false)
        hudVM.state = "paused"
        hudVM.statusMessage = "Interrupted (\(reason))"
        brainClient.sendEnvelope(
            type: "user.interrupt",
            epochId: currentEpoch,
            payload: UserInterruptPayload(reason: reason)
        )
    }

    private func pushAXSnapshotIfNeeded(force: Bool = false) {
        guard hudVM.isConnected, hudVM.screenEnabled || force else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let snap = AXTreeInspector.captureActiveWindowSnapshot() else { return }
            Task { @MainActor in
                guard let self else { return }
                self.brainClient.sendEnvelope(type: "ax.snapshot", epochId: self.currentEpoch, payload: snap)
            }
        }
    }

    private func refreshPermissions() {
        let prevAX = hudVM.hasAccessibilityPermission
        hudVM.hasScreenPermission = PermissionManager.hasScreenRecording()
        hudVM.hasAccessibilityPermission = PermissionManager.hasAccessibility()
        hudVM.hasMicPermission = PermissionManager.hasMicrophone()
        if !prevAX && hudVM.hasAccessibilityPermission {
            safetyMonitor.start()
        }
    }

    // MARK: - Inbound Message Dispatch

    private func handleTextMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let header = try? decoder.decode(GenericEnvelope.self, from: data) else {
            return
        }

        switch header.type {
        case "session.ready":
            if let env = try? decoder.decode(WireEnvelope<SessionReadyPayload>.self, from: data) {
                hudVM.statusMessage = "Ready (\(env.payload.provider): \(env.payload.model))"
            }

        case "hud.status":
            if let env = try? decoder.decode(WireEnvelope<HudStatusPayload>.self, from: data) {
                hudVM.state = env.payload.state
                if let msg = env.payload.message { hudVM.statusMessage = msg }
                if let tr = env.payload.transcript { hudVM.transcript = tr }
                if let ag = env.payload.agentText { hudVM.agentText = ag }
                if let ms = env.payload.latencyMs { hudVM.latencyMs = ms }
                safetyMonitor.isAgentActing = (env.payload.state == "acting")
            }

        case "overlay.draw":
            if let env = try? decoder.decode(WireEnvelope<OverlayDrawPayload>.self, from: data) {
                overlayStore.applyDraw(env.payload)
            }

        case "overlay.clear":
            if let env = try? decoder.decode(WireEnvelope<OverlayClearPayload>.self, from: data) {
                overlayStore.clear(ids: env.payload.ids)
            }

        case "audio.flush":
            audioIO.flushPlayback()

        case "confirm.request":
            guard header.epochId >= currentEpoch else { return }
            if let env = try? decoder.decode(WireEnvelope<ConfirmRequestPayload>.self, from: data) {
                safetyMonitor.isAgentActing = false
                overlayStore.showConfirm(env.payload)
                overlayController.setInteractive(true)
                hudVM.state = "confirming"
                hudVM.statusMessage = env.payload.title
            }

        case "capture.request_hd":
            if let env = try? decoder.decode(WireEnvelope<CaptureHDRequestPayload>.self, from: data) {
                let req = env.payload
                let epoch = currentEpoch
                pushAXSnapshotIfNeeded(force: true)
                Task {
                    if let (meta, jpeg) = await screenStreamer.captureHDFrame(requestId: req.requestId, roi: req.roi),
                       let packet = try? BinaryFraming.encodeHDFrame(metadata: meta, jpegData: jpeg, epochId: epoch) {
                        brainClient.sendBinary(packet)
                    }
                }
            }

        case "action.execute":
            if let env = try? decoder.decode(WireEnvelope<ActionCommandPayload>.self, from: data) {
                executeAction(env.payload, epochId: env.epochId)
            }

        default:
            break
        }
    }

    private func executeAction(_ cmd: ActionCommandPayload, epochId: Int) {
        guard epochId >= currentEpoch else {
            brainClient.sendEnvelope(
                type: "action.result",
                epochId: currentEpoch,
                payload: ActionResultPayload(actionId: cmd.actionId, ok: false, error: "stale_epoch")
            )
            return
        }

        guard hudVM.mode == .act else {
            brainClient.sendEnvelope(
                type: "action.result",
                epochId: currentEpoch,
                payload: ActionResultPayload(actionId: cmd.actionId, ok: false, error: "blocked_in_guide_mode")
            )
            return
        }

        var effectiveCmd = cmd
        if effectiveCmd.previewMs == nil {
            effectiveCmd.previewMs = hudVM.pacing.previewDelayMs
        }

        safetyMonitor.isAgentActing = true
        Task { [weak self] in
            guard let self else { return }
            let (ok, err) = await self.inputExecutor.execute(
                effectiveCmd,
                isStillValid: { [weak self] in
                    guard let self else { return false }
                    return epochId >= self.currentEpoch && self.hudVM.mode == .act
                },
                onPointerPreview: { [weak self] pt, label, ripple in
                    Task { @MainActor in
                        self?.overlayStore.showVirtualPointer(at: pt, label: label, ripple: ripple)
                    }
                }
            )
            self.safetyMonitor.isAgentActing = false
            self.brainClient.sendEnvelope(
                type: "action.result",
                epochId: self.currentEpoch,
                payload: ActionResultPayload(actionId: cmd.actionId, ok: ok, error: err)
            )
        }
    }

    private func runDemoOverlay() {
        let size = NSScreen.main?.frame.size ?? CGSize(width: 1440, height: 900)
        let cx = Double(size.width / 2)
        let cy = Double(size.height / 2)
        overlayStore.applyDraw(
            OverlayDrawPayload(
                items: [
                    OverlayItem(id: "demo_box", kind: .box, x: cx - 160, y: cy - 80, w: 320, h: 90, label: "Skywatch Highlight Box", color: .sky, ttlMs: 4000),
                    OverlayItem(id: "demo_circle", kind: .circle, x: cx + 210, y: cy - 35, w: 68, h: 68, label: "Target Button", color: .emerald, ttlMs: 4000),
                    OverlayItem(id: "demo_arrow", kind: .arrow, x: cx - 220, y: cy + 80, toX: cx - 150, toY: cy + 12, label: "Step 1", color: .amber, ttlMs: 4000),
                    OverlayItem(id: "demo_cursor", kind: .cursor, x: cx + 210, y: cy - 35, label: "Skywatch", color: .sky, ttlMs: 3200),
                    OverlayItem(id: "demo_ripple", kind: .ripple, x: cx + 210, y: cy - 35, color: .sky, ttlMs: 800)
                ],
                replace: true
            )
        )
    }
}
