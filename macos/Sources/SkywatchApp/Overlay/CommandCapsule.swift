import SwiftUI
import AppKit

/// Borderless NSPanel subclass that properly accepts keyboard focus & IME input on macOS.
final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

enum PermissionKind {
    case screenRecording
    case accessibility
    case microphone
}

@MainActor
final class HUDViewModel: ObservableObject {
    @Published var isConnected = false
    @Published var showDetails = false
    @Published var state: String = "idle"
    @Published var statusMessage: String = "正在启动引擎…"
    @Published var transcript: String = ""
    @Published var agentText: String = ""
    @Published var latencyMs: Int? = nil
    @Published var activeModelName: String = ""

    @Published var micLevel: Double = 0.0
    @Published var agentLevel: Double = 0.0

    @Published var provider: AgentProvider = .gemini
    @Published var mode: AgentMode = .act
    @Published var pacing: ActionPacing = .balanced
    @Published var micEnabled: Bool = false
    @Published var isRecordingPTT: Bool = false
    @Published var liveVoiceEnabled: Bool = false
    @Published var screenEnabled: Bool = true
    @Published var plannerEnabled: Bool = true
    @Published var forcePlanNext: Bool = false
    @Published var soundCuesEnabled: Bool = true
    @Published var inputText: String = ""

    @Published var hasScreenPermission: Bool = false
    @Published var hasAccessibilityPermission: Bool = false
    @Published var hasMicPermission: Bool = false

    @Published var activePlan: PlanUpdatePayload? = nil
    @Published var activityFeed: [ActivityEventPayload] = []
    @Published var metrics: SessionMetrics = SessionMetrics(axHits: 0, somHits: 0, visionHits: 0, framesSent: 0, actionsOk: 0)
    @Published var settingsState: SettingsStatePayload? = nil

    var onSubmitText: ((String, Bool) -> Void)?
    var onInterrupt: (() -> Void)?
    var onConfigChanged: (() -> Void)?
    var onTogglePTT: (() -> Void)?
    var onRequestPermissions: ((PermissionKind) -> Void)?
    var onTestOverlay: (() -> Void)?
    var onClearOverlay: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onOpenOnboarding: (() -> Void)?
    var onHeightPreferenceChanged: (() -> Void)?

    var liveAudioLevel: Double {
        max(micLevel, agentLevel)
    }

    var allPermissionsGranted: Bool {
        hasScreenPermission && hasAccessibilityPermission && hasMicPermission
    }

    var hasAnyAPIKey: Bool {
        provider == .ollama || (settingsState?.hasGeminiKey ?? false) || (settingsState?.hasOpenaiKey ?? false)
    }

    var isBusy: Bool {
        ["thinking", "acting", "confirming"].contains(state) || (activePlan?.status == "running")
    }

    var hasSecondaryDrawer: Bool {
        showDetails || activePlan != nil || !agentText.isEmpty || (!isConnected) || (!hasAnyAPIKey && settingsState != nil)
    }

    func appendActivity(_ event: ActivityEventPayload) {
        activityFeed.append(event)
        if activityFeed.count > 30 {
            activityFeed.removeFirst(activityFeed.count - 30)
        }
    }
}

struct CommandCapsuleView: View {
    @ObservedObject var vm: HUDViewModel
    @FocusState private var isInputFocused: Bool

    var body: some View {
        VStack(spacing: 8) {
            // Optional floating contextual card ABOVE the main input bar (clean Spotlight/Skydive feel)
            if vm.hasSecondaryDrawer {
                contextualCard
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            // Primary sleek single-row command bar (always crisp, minimal, directly typeable)
            primaryInputBar
        }
        .frame(width: 580)
        .animation(.spring(response: 0.25, dampingFraction: 0.86), value: vm.hasSecondaryDrawer)
        .onChange(of: vm.hasSecondaryDrawer) { _, _ in
            vm.onHeightPreferenceChanged?()
        }
    }

    // MARK: - Primary Single-Row Spotlight Bar

    private var primaryInputBar: some View {
        HStack(spacing: 10) {
            // Acoustic status orb (click toggles details)
            Button(action: {
                vm.showDetails.toggle()
                vm.onHeightPreferenceChanged?()
            }) {
                AcousticOrbView(
                    state: vm.state,
                    isConnected: vm.isConnected,
                    audioLevel: vm.liveAudioLevel
                )
            }
            .buttonStyle(.plain)
            .help("展开/收起状态与选项")

            // Direct focusable input field
            TextField(inputPlaceholder, text: $vm.inputText)
                .textFieldStyle(.plain)
                .font(.system(size: 14, weight: .regular))
                .foregroundColor(SkyTheme.textPrimary)
                .focused($isInputFocused)
                .onSubmit(submit)

            // Compact Mode Pill (引导 / 后台 / 操控)
            Button(action: {
                vm.mode = vm.mode.nextMode
                vm.onConfigChanged?()
            }) {
                HStack(spacing: 4) {
                    Image(systemName: modeIcon)
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(vm.mode.displayName)
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundColor(modeAccent)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(modeAccent.opacity(0.16))
                )
            }
            .buttonStyle(.plain)
            .help("点击切换模式：引导（只画框）/ 后台（CGEventPostToPid 不抢鼠标）/ 操控（真实鼠标键盘）")

            // Mic button: Push-to-Talk (click to start/stop) by default, or Live full-duplex when liveVoiceEnabled
            Button(action: {
                if vm.liveVoiceEnabled {
                    vm.micEnabled.toggle()
                    vm.onConfigChanged?()
                } else {
                    vm.onTogglePTT?()
                }
            }) {
                let active = vm.liveVoiceEnabled ? vm.micEnabled : vm.isRecordingPTT
                Image(systemName: active ? "mic.fill" : "mic")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(active ? .white : SkyTheme.textSecondary)
                    .frame(width: 30, height: 30)
                    .background(
                        Circle().fill(
                            active
                                ? (vm.isRecordingPTT ? SkyTheme.rose : SkyTheme.sky)
                                : SkyTheme.surfaceElevated
                        )
                    )
            }
            .buttonStyle(.plain)
            .help(
                vm.liveVoiceEnabled
                    ? (vm.micEnabled ? "关闭全双工语音" : "开启全双工语音")
                    : (vm.isRecordingPTT ? "点击结束录音并立刻执行" : "点击开始说话（说完再点一次即可执行）")
            )

            // Send OR Stop button
            if vm.isBusy {
                Button(action: { vm.onInterrupt?() }) {
                    HStack(spacing: 4) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 9))
                        Text("停止")
                            .font(.system(size: 11.5, weight: .bold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(SkyTheme.rose))
                }
                .buttonStyle(.plain)
                .help("立即停止当前操作 (Esc)")
            } else {
                Button(action: submit) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 25))
                        .foregroundColor(
                            vm.inputText.trimmingCharacters(in: .whitespaces).isEmpty
                                ? SkyTheme.textTertiary
                                : SkyTheme.sky
                        )
                }
                .buttonStyle(.plain)
                .disabled(vm.inputText.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(
            ZStack {
                VisualEffectBlur(material: .hudWindow)
                SkyTheme.glassTint
            }
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(
                        vm.isBusy ? SkyTheme.sky.opacity(0.55) : SkyTheme.hairlineStrong,
                        lineWidth: 1
                    )
            )
            .shadow(color: Color.black.opacity(0.45), radius: 22, y: 10)
        )
    }

    // MARK: - Contextual Floating Card (Appears Only When Needed)

    private var contextualCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Setup banner if API Key or Permissions missing
            if !vm.isConnected {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(vm.statusMessage)
                        .font(.system(size: 12))
                        .foregroundColor(SkyTheme.textSecondary)
                    Spacer()
                }
            } else if !vm.hasAnyAPIKey {
                HStack(spacing: 10) {
                    Image(systemName: "key.fill")
                        .foregroundColor(SkyTheme.amber)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("尚未配置模型 API Key（当前为本地演示模式）")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(SkyTheme.textPrimary)
                        Text("填入 Gemini 或 OpenAI Key 后即可实时看屏与语音操控")
                            .font(.system(size: 11))
                            .foregroundColor(SkyTheme.textSecondary)
                    }
                    Spacer()
                    Button("立即配置") { vm.onOpenOnboarding?() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }

            // Active Multi-Step Plan Timeline
            if let plan = vm.activePlan {
                PlanTimelineCard(plan: plan)
            }

            // Agent reply text
            if !vm.agentText.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11))
                        .foregroundColor(SkyTheme.sky)
                        .padding(.top, 2)
                    Text(vm.agentText)
                        .font(.system(size: 12.5))
                        .foregroundColor(SkyTheme.textPrimary)
                        .lineLimit(4)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Button(action: { vm.agentText = "" }) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(SkyTheme.textTertiary)
                    }
                    .buttonStyle(.plain)
                }
            }

            // Clean secondary toolbar when user clicks the orb to expand controls
            if vm.showDetails {
                Divider().background(SkyTheme.hairline)

                HStack(spacing: 8) {
                    Picker("", selection: $vm.provider) {
                        ForEach(AgentProvider.allCases) { p in
                            Text(p.shortName).tag(p)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 186)
                    .onChange(of: vm.provider) { _, _ in vm.onConfigChanged?() }

                    Button(action: {
                        vm.liveVoiceEnabled.toggle()
                        if !vm.liveVoiceEnabled {
                            vm.micEnabled = false
                        }
                        vm.onConfigChanged?()
                    }) {
                        Label(vm.liveVoiceEnabled ? "全双工 Live" : "直连 Terra", systemImage: vm.liveVoiceEnabled ? "waveform" : "bolt.fill")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(vm.liveVoiceEnabled ? .black : SkyTheme.sky)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(vm.liveVoiceEnabled ? SkyTheme.violet : SkyTheme.surfaceElevated))
                    }
                    .buttonStyle(.plain)
                    .help("切换：直连 Terra 流式模式（推荐，更快更准） / 全双工 Live 语音模式")

                    Button(action: {
                        vm.screenEnabled.toggle()
                        vm.onConfigChanged?()
                    }) {
                        Label(vm.screenEnabled ? "看屏中" : "已暂停看屏", systemImage: vm.screenEnabled ? "eye.fill" : "eye.slash")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(vm.screenEnabled ? SkyTheme.emerald : SkyTheme.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(SkyTheme.surfaceElevated))
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button("画框演示") { vm.onTestOverlay?() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(SkyTheme.sky)

                    Button(action: { vm.onOpenSettings?() }) {
                        Label("设置", systemImage: "gearshape")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(SkyTheme.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(SkyTheme.surfaceElevated))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            ZStack {
                VisualEffectBlur(material: .hudWindow)
                SkyTheme.glassTint
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(SkyTheme.hairline, lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.38), radius: 18, y: 8)
        )
    }

    private var modeIcon: String {
        switch vm.mode {
        case .guide: return "sparkles"
        case .background: return "rectangle.stack.badge.play"
        case .act: return "cursorarrow.click.2"
        }
    }

    private var modeAccent: Color {
        switch vm.mode {
        case .guide: return SkyTheme.emerald
        case .background: return SkyTheme.violet
        case .act: return SkyTheme.sky
        }
    }

    private var inputPlaceholder: String {
        if !vm.isConnected { return "正在连接本地引擎…" }
        if vm.isRecordingPTT { return "正在录音… 说完再点一下红色麦克风立刻执行" }
        if !vm.hasAnyAPIKey { return "点上方「立即配置」填入 API Key，或切换本地 Ollama…" }
        switch vm.mode {
        case .guide:
            return "引导模式：输入或说话，我直接在屏幕上画框指给你看…"
        case .background:
            return "后台模式：不抢鼠标/不切焦点，静默操作目标应用…"
        case .act:
            return "操控模式：输入指令或点麦克风说话，流式直驱执行…"
        }
    }

    private func submit() {
        let trimmed = vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let usePlan = vm.forcePlanNext
        vm.inputText = ""
        vm.forcePlanNext = false
        vm.onSubmitText?(trimmed, usePlan)
    }
}

private struct PlanTimelineCard: View {
    let plan: PlanUpdatePayload

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Image(systemName: "list.bullet.rectangle.portrait")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(SkyTheme.violet)
                Text(plan.goal)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(SkyTheme.textPrimary)
                    .lineLimit(1)
                Spacer()
                Text(plan.status == "done" ? "已完成" : (plan.status == "running" ? "执行中" : "已停止"))
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(plan.status == "done" ? SkyTheme.emerald : SkyTheme.violet)
            }

            ForEach(plan.steps) { step in
                HStack(spacing: 6) {
                    stepIcon(step.status).frame(width: 14)
                    Text(step.title)
                        .font(.system(size: 11.5))
                        .foregroundColor(step.status == "done" ? SkyTheme.textSecondary : SkyTheme.textPrimary)
                        .lineLimit(1)
                    Spacer()
                    if let src = step.source, !src.isEmpty {
                        Text(src.uppercased())
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(SkyTheme.sky)
                    }
                }
            }
        }
        .padding(9)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(SkyTheme.surfaceSubtle)
        )
    }

    @ViewBuilder
    private func stepIcon(_ status: String) -> some View {
        switch status {
        case "done":
            Image(systemName: "checkmark.circle.fill").font(.system(size: 11)).foregroundColor(SkyTheme.emerald)
        case "in_progress":
            Image(systemName: "arrow.trianglehead.2.clockwise.rotate.90.circle.fill").font(.system(size: 11)).foregroundColor(SkyTheme.sky)
        case "failed":
            Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundColor(SkyTheme.rose)
        default:
            Image(systemName: "circle").font(.system(size: 10)).foregroundColor(SkyTheme.textTertiary)
        }
    }
}

// MARK: - Floating HUD Window Controller

@MainActor
final class HUDWindowController {
    let window: KeyablePanel
    private let viewModel: HUDViewModel

    init(viewModel: HUDViewModel) {
        self.viewModel = viewModel
        let panel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 596, height: 180),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.title = "SkywatchHUD"

        let hosting = NSHostingView(rootView: CommandCapsuleView(vm: viewModel))
        panel.contentView = hosting

        self.window = panel
        fitToContent(recenter: true)
    }

    func fitToContent(recenter: Bool = false) {
        let targetW: CGFloat = 596
        let targetH: CGFloat = viewModel.hasSecondaryDrawer ? 220 : 66

        if recenter, let screen = NSScreen.main {
            let vf = screen.visibleFrame
            let origin = NSPoint(x: vf.midX - targetW / 2, y: vf.minY + 28)
            window.setFrame(NSRect(origin: origin, size: NSSize(width: targetW, height: targetH)), display: true, animate: false)
        } else {
            let cur = window.frame
            let newFrame = NSRect(x: cur.midX - targetW / 2, y: cur.minY, width: targetW, height: targetH)
            window.setFrame(newFrame, display: true, animate: true)
        }
    }

    func toggle() {
        if window.isVisible {
            window.orderOut(nil)
        } else {
            show()
        }
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}
