import Foundation
import AppKit
import SwiftUI

@MainActor
final class AppController: ObservableObject {
    let hudVM = HUDViewModel()
    let overlayStore = OverlayStore()

    private let overlayController: OverlayWindowController
    private let hudController: HUDWindowController
    private let onboardingController = OnboardingWindowController()
    private let preferencesController = PreferencesWindowController()
    private let brainProcess = BrainProcessManager()
    private let brainClient: BrainClient
    private let screenStreamer = ScreenStreamer()
    private let audioIO = AudioIO()
    private let inputExecutor = InputExecutor()
    private let safetyMonitor = SafetyMonitor()
    private let soundCues = SoundCues()

    private var hotKey: GlobalHotKey?
    private var axTimer: Timer?
    private var permissionTimer: Timer?

    private var currentEpoch: Int = 1
    private var didCheckOnboarding = false
    private var backgroundTargetPid: pid_t? = nil
    private let decoder = JSONDecoder()

    init() {
        let envPort = ProcessInfo.processInfo.environment["SKYWATCH_PORT"].flatMap(Int.init)
        let port = envPort ?? LocalPortPicker.findFreePort()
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

    func openPreferences() {
        brainClient.sendEnvelope(type: "settings.get", epochId: currentEpoch, payload: EmptyPayload())
        preferencesController.show(
            vm: hudVM,
            onSaveSettings: { [weak self] patch in
                self?.sendSettingsUpdate(patch)
            },
            onUpdateAppAuth: { [weak self] bundleId, appName, decision in
                self?.sendAppAuthUpdate(bundleId: bundleId, appName: appName, decision: decision)
            },
            onOpenOnboarding: { [weak self] in
                self?.openOnboarding()
            }
        )
    }

    func openOnboarding() {
        brainClient.sendEnvelope(type: "settings.get", epochId: currentEpoch, payload: EmptyPayload())
        onboardingController.show(
            vm: hudVM,
            onSaveKeys: { [weak self] geminiKey, openaiKey, provider in
                guard let self else { return }
                self.hudVM.provider = provider
                self.sendSettingsUpdate(
                    SettingsUpdatePayload(
                        geminiApiKey: geminiKey,
                        openaiApiKey: openaiKey,
                        defaultProvider: provider.rawValue
                    )
                )
            }
        )
    }

    func runDemoOverlay() {
        let displays = DisplayTopology.allDisplays()
        let rect = displays.first(where: { $0.descriptor.isPrimary })?.cgRect ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let cx = Double(rect.midX)
        let cy = Double(rect.midY)
        overlayStore.applyDraw(
            OverlayDrawPayload(
                items: [
                    OverlayItem(id: "demo_box", kind: .box, x: cx - 180, y: cy - 90, w: 340, h: 92, label: "Step 1 · Target Control", stepNumber: 1, color: .sky, ttlMs: 4800),
                    OverlayItem(id: "demo_circle", kind: .circle, x: cx + 225, y: cy - 42, w: 72, h: 72, label: "Confirm Button", stepNumber: 2, color: .emerald, ttlMs: 4800),
                    OverlayItem(id: "demo_arrow", kind: .arrow, x: cx - 250, y: cy + 95, toX: cx - 170, toY: cy + 12, label: "Click here next", color: .amber, ttlMs: 4800),
                    OverlayItem(id: "demo_cursor", kind: .cursor, x: cx + 225, y: cy - 42, label: "Skywatch", color: .sky, ttlMs: 3600),
                    OverlayItem(id: "demo_ripple", kind: .ripple, x: cx + 225, y: cy - 42, color: .sky, ttlMs: 800)
                ],
                replace: true,
                edgeState: "guiding"
            )
        )
        Task {
            try? await Task.sleep(nanoseconds: 4_800_000_000)
            if self.overlayStore.items.isEmpty && self.overlayStore.pendingConfirm == nil {
                self.overlayStore.edgeState = "idle"
            }
        }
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
        hudVM.onSubmitText = { [weak self] text, usePlanner in
            guard let self else { return }
            self.currentEpoch += 1
            self.audioIO.flushPlayback()
            self.overlayStore.clearAll(keepConfirm: false)
            self.overlayController.setInteractive(false)
            self.hudVM.transcript = text
            self.hudVM.state = "thinking"
            self.overlayStore.edgeState = self.hudVM.mode == .guide ? "guiding" : "acting"
            self.hudVM.appendActivity(ActivityEventPayload(id: UUID().uuidString, tsMs: nowMs(), role: "user", title: text, detail: usePlanner ? "Planner" : nil, badge: usePlanner ? "PLAN" : nil))
            self.pushAXSnapshotIfNeeded(force: true)
            self.brainClient.sendEnvelope(
                type: "user.text",
                epochId: self.currentEpoch,
                payload: UserTextPayload(text: text, usePlanner: usePlanner)
            )
        }

        hudVM.onInterrupt = { [weak self] in
            self?.triggerInterrupt(reason: "hud_stop")
        }

        hudVM.onConfigChanged = { [weak self] in
            self?.applyConfigChange()
        }

        hudVM.onTogglePTT = { [weak self] in
            self?.togglePushToTalk()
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

        hudVM.onClearOverlay = { [weak self] in
            self?.overlayStore.clearAll(keepConfirm: false)
            self?.overlayStore.edgeState = "idle"
            self?.overlayController.setInteractive(false)
        }

        hudVM.onOpenSettings = { [weak self] in
            self?.openPreferences()
        }

        hudVM.onOpenOnboarding = { [weak self] in
            self?.openOnboarding()
        }

        hudVM.onHeightPreferenceChanged = { [weak self] in
            self?.hudController.fitToContent(recenter: false)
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
                self.soundCues.play(.interrupt)
                self.hudVM.state = "paused"
                self.hudVM.statusMessage = "已取消当前操作"
            }
        }

        overlayStore.onAppAuthDecision = { [weak self] authId, decision in
            guard let self else { return }
            self.overlayController.setInteractive(false)
            self.brainClient.sendEnvelope(
                type: "app_auth.decision",
                epochId: self.currentEpoch,
                payload: AppAuthDecisionPayload(authId: authId, decision: decision)
            )
            if decision == "deny" || decision == "guide_only" {
                self.soundCues.play(.interrupt)
                self.hudVM.state = "paused"
                self.hudVM.statusMessage = decision == "guide_only" ? "已设为仅引导模式" : "已拒绝本次应用操控"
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

        screenStreamer.onActiveDisplayChanged = { [weak self] rect in
            guard let self else { return }
            Task { @MainActor in
                self.brainClient.sendEnvelope(type: "display.active", epochId: self.currentEpoch, payload: rect)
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

        audioIO.onMicLevel = { [weak self] level in
            Task { @MainActor in
                self?.hudVM.micLevel = level
            }
        }

        audioIO.onAgentLevel = { [weak self] level in
            Task { @MainActor in
                self?.hudVM.agentLevel = level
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
                self?.overlayStore.edgeState = "idle"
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
        hudVM.statusMessage = "已连接"
        hudController.fitToContent(recenter: false)

        let displays = DisplayTopology.allDisplays().map { $0.descriptor }
        let hello = SessionHelloPayload(
            screen: DisplayTopology.primaryGeometry(),
            displays: displays,
            provider: hudVM.provider.rawValue,
            mode: hudVM.mode.rawValue,
            pacing: hudVM.pacing.rawValue,
            plannerEnabled: hudVM.plannerEnabled
        )
        brainClient.sendEnvelope(type: "session.hello", epochId: currentEpoch, payload: hello)
        brainClient.sendEnvelope(type: "settings.get", epochId: currentEpoch, payload: EmptyPayload())

        if hudVM.screenEnabled {
            Task { await screenStreamer.start() }
        }
        if hudVM.micEnabled {
            audioIO.startMic()
        }
        pushAXSnapshotIfNeeded(force: true)
    }

    private func togglePushToTalk() {
        if hudVM.isRecordingPTT {
            hudVM.isRecordingPTT = false
            hudVM.state = "thinking"
            hudVM.statusMessage = "正在识别语音…"
            soundCues.play(.tick)
            if let wav = audioIO.stopPushToTalkAndBuildWAV() {
                currentEpoch += 1
                pushAXSnapshotIfNeeded(force: true)
                let packet = BinaryFraming.encode(type: .pttWAV, epochId: currentEpoch, payload: wav)
                brainClient.sendBinary(packet)
            } else {
                hudVM.state = "idle"
                hudVM.statusMessage = "录音太短，请再试一次"
            }
        } else {
            guard PermissionManager.hasMicrophone() else {
                PermissionManager.requestMicrophone { [weak self] _ in
                    self?.refreshPermissions()
                }
                return
            }
            currentEpoch += 1
            audioIO.flushPlayback()
            hudVM.isRecordingPTT = true
            hudVM.state = "listening"
            hudVM.statusMessage = "正在听你说话…"
            soundCues.play(.tick)
            audioIO.startPushToTalk()
        }
    }

    private func applyConfigChange() {
        soundCues.enabled = hudVM.soundCuesEnabled
        safetyMonitor.isBackgroundMode = (hudVM.mode == .background)
        if hudVM.mode != .background {
            backgroundTargetPid = nil
            inputExecutor.resetBackgroundTarget()
        }
        if hudVM.screenEnabled {
            Task { await screenStreamer.start() }
        } else {
            Task { await screenStreamer.stop() }
        }

        if hudVM.liveVoiceEnabled && hudVM.micEnabled {
            audioIO.startMic()
        } else if !hudVM.isRecordingPTT {
            audioIO.stopMic()
        }

        let cfg = UIConfigPayload(
            provider: hudVM.provider.rawValue,
            mode: hudVM.mode.rawValue,
            pacing: hudVM.pacing.rawValue,
            micEnabled: hudVM.micEnabled,
            screenEnabled: hudVM.screenEnabled,
            plannerEnabled: hudVM.plannerEnabled,
            liveVoiceEnabled: hudVM.liveVoiceEnabled
        )
        brainClient.sendEnvelope(type: "ui.config", epochId: currentEpoch, payload: cfg)
    }

    private func sendSettingsUpdate(_ patch: SettingsUpdatePayload) {
        if let apps = patch.privacyBlockedApps {
            Task { await screenStreamer.updateBlockedApps(apps) }
        }
        brainClient.sendEnvelope(type: "settings.update", epochId: currentEpoch, payload: patch)
    }

    private func sendAppAuthUpdate(bundleId: String, appName: String?, decision: String) {
        brainClient.sendEnvelope(
            type: "app_auth.update",
            epochId: currentEpoch,
            payload: AppAuthUpdatePayload(bundleId: bundleId, appName: appName, decision: decision)
        )
    }

    private func triggerInterrupt(reason: String) {
        currentEpoch += 1
        safetyMonitor.isAgentActing = false
        backgroundTargetPid = nil
        inputExecutor.resetBackgroundTarget()
        soundCues.play(.interrupt)
        audioIO.flushPlayback()
        overlayStore.clearAll(keepConfirm: false)
        overlayStore.edgeState = "idle"
        overlayController.setInteractive(false)
        hudVM.state = "paused"
        hudVM.statusMessage = "已停止 (\(reason))"
        if var plan = hudVM.activePlan, plan.status == "running" {
            plan.status = "cancelled"
            hudVM.activePlan = plan
        }
        hudVM.appendActivity(ActivityEventPayload(id: UUID().uuidString, tsMs: nowMs(), role: "safety", title: "Interrupted", detail: reason, badge: "STOP"))
        brainClient.sendEnvelope(
            type: "user.interrupt",
            epochId: currentEpoch,
            payload: UserInterruptPayload(reason: reason)
        )
    }

    private func pushAXSnapshotIfNeeded(force: Bool = false) {
        guard hudVM.isConnected, hudVM.screenEnabled || force else { return }
        let targetPid = (hudVM.mode == .background) ? backgroundTargetPid : nil
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let snap = AXTreeInspector.captureWindowSnapshot(forPid: targetPid) else { return }
            if let wf = snap.windowFrame {
                Task { await self?.screenStreamer.switchToDisplay(containing: wf.cgRect) }
            }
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
                hudVM.activeModelName = env.payload.model
                hudVM.statusMessage = "Ready (\(env.payload.provider): \(env.payload.model))"
                if let p = env.payload.plannerEnabled {
                    hudVM.plannerEnabled = p
                }
            }

        case "settings.state":
            if let env = try? decoder.decode(WireEnvelope<SettingsStatePayload>.self, from: data) {
                hudVM.settingsState = env.payload
                hudVM.plannerEnabled = env.payload.plannerEnabled
                if let p = AgentProvider(rawValue: env.payload.defaultProvider) {
                    hudVM.provider = p
                }
                Task { await screenStreamer.updateBlockedApps(env.payload.privacyBlockedApps) }
                if !didCheckOnboarding {
                    didCheckOnboarding = true
                    let needsSetup = (!env.payload.hasGeminiKey && !env.payload.hasOpenaiKey && hudVM.provider != .ollama) || !hudVM.hasScreenPermission
                    if needsSetup {
                        openOnboarding()
                    }
                }
            }

        case "mode.sync":
            if let env = try? decoder.decode(WireEnvelope<ModeSyncPayload>.self, from: data),
               let newMode = AgentMode(rawValue: env.payload.mode) {
                hudVM.mode = newMode
                safetyMonitor.isBackgroundMode = (newMode == .background)
                if newMode != .background {
                    backgroundTargetPid = nil
                    inputExecutor.resetBackgroundTarget()
                }
            }

        case "hud.status":
            if let env = try? decoder.decode(WireEnvelope<HudStatusPayload>.self, from: data) {
                hudVM.state = env.payload.state
                if let msg = env.payload.message { hudVM.statusMessage = msg }
                if let tr = env.payload.transcript { hudVM.transcript = tr }
                if let ag = env.payload.agentText { hudVM.agentText = ag }
                if let ms = env.payload.latencyMs { hudVM.latencyMs = ms }
                if let m = env.payload.metrics { hudVM.metrics = m }
                safetyMonitor.isAgentActing = (env.payload.state == "acting")
                if env.payload.state == "idle" || env.payload.state == "paused" {
                    if overlayStore.pendingConfirm == nil {
                        overlayStore.edgeState = "idle"
                    }
                } else if env.payload.state == "acting" {
                    overlayStore.edgeState = "acting"
                } else if env.payload.state == "listening" && hudVM.micEnabled {
                    overlayStore.edgeState = hudVM.mode == .guide ? "guiding" : "watching"
                }
            }

        case "plan.update":
            if let env = try? decoder.decode(WireEnvelope<PlanUpdatePayload>.self, from: data) {
                hudVM.activePlan = env.payload
                if env.payload.status == "done" {
                    soundCues.play(.done)
                }
            }

        case "activity.event":
            if let env = try? decoder.decode(WireEnvelope<ActivityEventPayload>.self, from: data) {
                hudVM.appendActivity(env.payload)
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
            if header.epochId > currentEpoch {
                currentEpoch = header.epochId
            }
            audioIO.flushPlayback()

        case "confirm.request":
            guard header.epochId >= currentEpoch else { return }
            if let env = try? decoder.decode(WireEnvelope<ConfirmRequestPayload>.self, from: data) {
                safetyMonitor.isAgentActing = false
                soundCues.play(.confirm)
                overlayStore.showConfirm(env.payload)
                overlayController.setInteractive(true, for: env.payload.targetRect)
                hudVM.state = "confirming"
                hudVM.statusMessage = env.payload.title
            }

        case "app_auth.request":
            guard header.epochId >= currentEpoch else { return }
            if let env = try? decoder.decode(WireEnvelope<AppAuthRequestPayload>.self, from: data) {
                safetyMonitor.isAgentActing = false
                soundCues.play(.confirm)
                overlayStore.showAppAuth(env.payload)
                overlayController.setInteractive(true, for: env.payload.targetRect)
                hudVM.state = "confirming"
                hudVM.statusMessage = "等待授权操控：\(env.payload.appName)"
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
                payload: ActionResultPayload(actionId: cmd.actionId, ok: false, error: "stale_epoch", uiChanged: false, output: nil, postAx: nil)
            )
            return
        }

        let readOnlyTools: Set<String> = ["wait", "clipboard_read"]
        let isActingAllowed = (hudVM.mode == .act || hudVM.mode == .background)
        guard isActingAllowed || readOnlyTools.contains(cmd.kind) else {
            brainClient.sendEnvelope(
                type: "action.result",
                epochId: currentEpoch,
                payload: ActionResultPayload(actionId: cmd.actionId, ok: false, error: "blocked_in_guide_mode", uiChanged: false, output: nil, postAx: nil)
            )
            return
        }

        var effectiveCmd = cmd
        if effectiveCmd.previewMs == nil {
            effectiveCmd.previewMs = hudVM.pacing.previewDelayMs
        }
        if effectiveCmd.executionMode == nil {
            effectiveCmd.executionMode = (hudVM.mode == .background) ? "background" : "act"
        }

        safetyMonitor.isBackgroundMode = (effectiveCmd.executionMode == "background")
        safetyMonitor.isAgentActing = true
        soundCues.enabled = hudVM.soundCuesEnabled
        Task { [weak self] in
            guard let self else { return }
            let outcome = await self.inputExecutor.execute(
                effectiveCmd,
                isStillValid: { [weak self] in
                    guard let self else { return false }
                    return epochId >= self.currentEpoch && (self.hudVM.mode == .act || self.hudVM.mode == .background || readOnlyTools.contains(cmd.kind))
                },
                onPointerPreview: { [weak self] pt, label, ripple in
                    Task { @MainActor in
                        if ripple {
                            self?.soundCues.play(.tick)
                        }
                        self?.overlayStore.showVirtualPointer(at: pt, label: label, ripple: ripple)
                    }
                }
            )
            self.safetyMonitor.isAgentActing = false
            if effectiveCmd.executionMode == "background", let pid = outcome.postAx?.pid {
                self.backgroundTargetPid = pid
            }
            if let wf = outcome.postAx?.windowFrame {
                await self.screenStreamer.switchToDisplay(containing: wf.cgRect)
            }
            self.brainClient.sendEnvelope(
                type: "action.result",
                epochId: self.currentEpoch,
                payload: ActionResultPayload(
                    actionId: cmd.actionId,
                    ok: outcome.ok,
                    error: outcome.error,
                    uiChanged: outcome.uiChanged,
                    output: outcome.output,
                    postAx: outcome.postAx
                )
            )
        }
    }
}
