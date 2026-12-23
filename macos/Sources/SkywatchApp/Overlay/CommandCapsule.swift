import SwiftUI
import AppKit

enum PermissionKind {
    case screenRecording
    case accessibility
    case microphone
}

@MainActor
final class HUDViewModel: ObservableObject {
    @Published var isConnected = false
    @Published var isExpanded = true
    @Published var state: String = "idle"
    @Published var statusMessage: String = "Connecting to Skywatch Brain..."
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
    var onRequestPermissions: ((PermissionKind) -> Void)?
    var onTestOverlay: (() -> Void)?
    var onClearOverlay: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onOpenOnboarding: (() -> Void)?
    var onToggleExpand: ((Bool) -> Void)?

    var liveAudioLevel: Double {
        max(micLevel, agentLevel)
    }

    var allPermissionsGranted: Bool {
        hasScreenPermission && hasAccessibilityPermission && hasMicPermission
    }

    var hasAnyAPIKey: Bool {
        (settingsState?.hasGeminiKey ?? false) || (settingsState?.hasOpenaiKey ?? false)
    }

    func appendActivity(_ event: ActivityEventPayload) {
        activityFeed.append(event)
        if activityFeed.count > 40 {
            activityFeed.removeFirst(activityFeed.count - 40)
        }
    }
}

struct CommandCapsuleView: View {
    @ObservedObject var vm: HUDViewModel

    private let quickPrompts = [
        ("引导当前界面", false),
        ("总结这个窗口内容", false),
        ("规划多步任务", true)
    ]

    var body: some View {
        VStack(spacing: 0) {
            compactHeaderBar

            if vm.isExpanded {
                Divider()
                    .background(SkyTheme.hairline)
                    .padding(.horizontal, 12)

                expandedDrawerBody
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .frame(width: vm.isExpanded ? 620 : 560)
        .background(
            ZStack {
                VisualEffectBlur(material: .hudWindow)
                SkyTheme.glassTint
            }
            .clipShape(RoundedRectangle(cornerRadius: vm.isExpanded ? 20 : 30, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: vm.isExpanded ? 20 : 30, style: .continuous)
                    .strokeBorder(SkyTheme.hairline, lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.48), radius: 24, y: 12)
        )
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: vm.isExpanded)
    }

    // MARK: - Compact Pill Bar (Always Visible)

    private var compactHeaderBar: some View {
        HStack(spacing: 10) {
            AcousticOrbView(
                state: vm.state,
                isConnected: vm.isConnected,
                audioLevel: vm.liveAudioLevel
            )

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(vm.isConnected ? headerTitle : "Reconnecting")
                        .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                        .foregroundColor(SkyTheme.textPrimary)
                        .lineLimit(1)

                    if let ms = vm.latencyMs {
                        Text("\(ms)ms")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundColor(SkyTheme.textSecondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(SkyTheme.surfaceElevated))
                    }
                }

                Text(compactSubtitle)
                    .font(.system(size: 11))
                    .foregroundColor(SkyTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            // Mic button
            Button(action: {
                vm.micEnabled.toggle()
                vm.onConfigChanged?()
            }) {
                Image(systemName: vm.micEnabled ? "mic.fill" : "mic.slash")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(vm.micEnabled ? .black : SkyTheme.textPrimary)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(vm.micEnabled ? SkyTheme.sky : SkyTheme.surfaceElevated))
            }
            .buttonStyle(.plain)
            .help("Voice steering (AEC enabled)")

            // Guide / Act compact switch
            HStack(spacing: 2) {
                modeChip(.guide, icon: "sparkles")
                modeChip(.act, icon: "cursorarrow.click.2")
            }
            .padding(2)
            .background(Capsule().fill(SkyTheme.surfaceSubtle))
            .overlay(Capsule().strokeBorder(SkyTheme.hairline, lineWidth: 0.8))

            // Setup indicator if missing permissions or keys
            if !vm.allPermissionsGranted || !vm.hasAnyAPIKey {
                Button(action: { vm.onOpenOnboarding?() }) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(SkyTheme.amber)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(SkyTheme.amber.opacity(0.16)))
                }
                .buttonStyle(.plain)
                .help("Complete Skywatch Setup")
            }

            // Expand/Collapse drawer
            Button(action: {
                vm.isExpanded.toggle()
                vm.onToggleExpand?(vm.isExpanded)
            }) {
                Image(systemName: vm.isExpanded ? "chevron.down" : "chevron.up")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(SkyTheme.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(SkyTheme.surfaceElevated))
            }
            .buttonStyle(.plain)
            .help(vm.isExpanded ? "Collapse to compact pill" : "Expand command studio")

            // Emergency Stop
            Button(action: { vm.onInterrupt?() }) {
                HStack(spacing: 4) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 8.5))
                    Text("Esc")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                }
                .foregroundColor(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(Capsule().fill(SkyTheme.rose))
            }
            .buttonStyle(.plain)
            .help("Emergency stop (Esc or move physical mouse)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private func modeChip(_ target: AgentMode, icon: String) -> some View {
        let selected = vm.mode == target
        return Button(action: {
            vm.mode = target
            vm.onConfigChanged?()
        }) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                Text(target.displayName)
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundColor(selected ? .black : SkyTheme.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(selected ? (target == .guide ? SkyTheme.emerald : SkyTheme.sky) : Color.clear)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Expanded Studio Drawer

    private var expandedDrawerBody: some View {
        VStack(spacing: 10) {
            // Active Slow-Brain Multi-Step Plan Timeline
            if let plan = vm.activePlan {
                PlanTimelineCard(plan: plan)
            }

            // Recent Activity / Caption Feed
            if !vm.activityFeed.isEmpty {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(vm.activityFeed.suffix(6)) { ev in
                            ActivityRowView(event: ev)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: 110)
            } else if vm.inputText.isEmpty {
                // Quick prompt suggestions in empty state
                HStack(spacing: 6) {
                    ForEach(quickPrompts, id: \.0) { title, isPlan in
                        Button(action: {
                            if isPlan {
                                vm.forcePlanNext = true
                                vm.inputText = ""
                            } else {
                                vm.onSubmitText?(title, false)
                            }
                        }) {
                            HStack(spacing: 4) {
                                Image(systemName: isPlan ? "list.bullet.indent" : "sparkle")
                                    .font(.system(size: 10))
                                    .foregroundColor(isPlan ? SkyTheme.violet : SkyTheme.sky)
                                Text(title)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(SkyTheme.textSecondary)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(SkyTheme.surfaceElevated))
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
            }

            // Input Row
            HStack(spacing: 8) {
                Button(action: { vm.forcePlanNext.toggle() }) {
                    HStack(spacing: 4) {
                        Image(systemName: "brain.head.profile")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Plan")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundColor(vm.forcePlanNext ? .black : SkyTheme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(vm.forcePlanNext ? SkyTheme.violet : SkyTheme.surfaceElevated)
                    )
                }
                .buttonStyle(.plain)
                .help("Route next command through Slow-Brain multi-step Planner")

                TextField(
                    vm.mode == .guide
                        ? "Ask Skywatch to explain or point out anything on screen…"
                        : "Tell Skywatch what to do (Enter to run, Option+Space to hide)…",
                    text: $vm.inputText
                )
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundColor(SkyTheme.textPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(SkyTheme.surfaceElevated)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(SkyTheme.hairline, lineWidth: 0.8)
                        )
                )
                .onSubmit(submit)

                Button(action: submit) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 24))
                        .foregroundColor(
                            vm.inputText.trimmingCharacters(in: .whitespaces).isEmpty
                                ? SkyTheme.textTertiary
                                : SkyTheme.sky
                        )
                }
                .buttonStyle(.plain)
            }

            // Footer Controls Bar
            HStack(spacing: 8) {
                // Provider switch
                Picker("", selection: $vm.provider) {
                    ForEach(AgentProvider.allCases) { p in
                        Text(p.shortName).tag(p)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 122)
                .onChange(of: vm.provider) { _, _ in vm.onConfigChanged?() }

                // Screen live toggle
                Button(action: {
                    vm.screenEnabled.toggle()
                    vm.onConfigChanged?()
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: vm.screenEnabled ? "eye.fill" : "eye.slash")
                            .font(.system(size: 10.5))
                        Text(vm.screenEnabled ? "Screen On" : "Screen Off")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundColor(vm.screenEnabled ? SkyTheme.emerald : SkyTheme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(SkyTheme.surfaceElevated))
                }
                .buttonStyle(.plain)

                // Pacing menu
                Menu {
                    ForEach(ActionPacing.allCases) { pace in
                        Button(action: {
                            vm.pacing = pace
                            vm.onConfigChanged?()
                        }) {
                            HStack {
                                Text(pace.displayName)
                                if vm.pacing == pace { Image(systemName: "checkmark") }
                            }
                        }
                    }
                    Divider()
                    Button("Demo Overlay") { vm.onTestOverlay?() }
                    Button("Clear Overlays") { vm.onClearOverlay?() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "gauge.with.dots.needle.67percent")
                            .font(.system(size: 10.5))
                        Text(vm.pacing.displayName)
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundColor(SkyTheme.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(SkyTheme.surfaceElevated))
                }
                .menuStyle(.borderlessButton)

                Spacer()

                // Grounding telemetry pill
                if vm.metrics.axHits + vm.metrics.somHits + vm.metrics.visionHits > 0 {
                    Text("AX \(vm.metrics.axHits) · SoM \(vm.metrics.somHits)")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundColor(SkyTheme.textTertiary)
                }

                // Settings studio
                Button(action: { vm.onOpenSettings?() }) {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 12))
                        .foregroundColor(SkyTheme.textSecondary)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(SkyTheme.surfaceElevated))
                }
                .buttonStyle(.plain)
                .help("Skywatch Preferences (⌘,)")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private func submit() {
        let trimmed = vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let usePlan = vm.forcePlanNext
        vm.inputText = ""
        vm.forcePlanNext = false
        vm.onSubmitText?(trimmed, usePlan)
    }

    private var headerTitle: String {
        if let plan = vm.activePlan, plan.status == "running" {
            let doneCount = plan.steps.filter { $0.status == "done" }.count
            return "Plan \(doneCount)/\(plan.steps.count) · \(vm.state.capitalized)"
        }
        return "\(vm.provider.displayName) · \(vm.state.capitalized)"
    }

    private var compactSubtitle: String {
        if !vm.agentText.isEmpty { return vm.agentText }
        if !vm.transcript.isEmpty { return "You: \(vm.transcript)" }
        return vm.statusMessage
    }
}

private struct PlanTimelineCard: View {
    let plan: PlanUpdatePayload

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "list.bullet.rectangle.portrait")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(SkyTheme.violet)
                Text(plan.goal)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(SkyTheme.textPrimary)
                    .lineLimit(1)
                Spacer()
                Text(plan.status.uppercased())
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundColor(planBadgeColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(planBadgeColor.opacity(0.16)))
            }

            ForEach(plan.steps) { step in
                HStack(spacing: 7) {
                    stepIcon(step.status)
                        .frame(width: 14)
                    Text(step.title)
                        .font(.system(size: 11))
                        .foregroundColor(step.status == "done" ? SkyTheme.textSecondary : SkyTheme.textPrimary)
                        .strikethrough(step.status == "done", color: SkyTheme.textTertiary)
                        .lineLimit(1)
                    Spacer()
                    if let src = step.source, !src.isEmpty {
                        Text(src.uppercased())
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(SkyTheme.sky)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(SkyTheme.sky.opacity(0.14)))
                    }
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(SkyTheme.surfaceSubtle)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(SkyTheme.violet.opacity(0.32), lineWidth: 1)
                )
        )
    }

    private var planBadgeColor: Color {
        switch plan.status {
        case "done": return SkyTheme.emerald
        case "failed", "cancelled": return SkyTheme.rose
        default: return SkyTheme.violet
        }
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

private struct ActivityRowView: View {
    let event: ActivityEventPayload

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(roleColor)
                .frame(width: 6, height: 6)
            Text(event.title)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(SkyTheme.textPrimary)
                .lineLimit(1)
            if let detail = event.detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 10.5))
                    .foregroundColor(SkyTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer()
            if let badge = event.badge, !badge.isEmpty {
                Text(badge)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(roleColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(roleColor.opacity(0.14)))
            }
        }
    }

    private var roleColor: Color {
        switch event.role {
        case "user": return SkyTheme.sky
        case "agent": return SkyTheme.emerald
        case "safety": return SkyTheme.amber
        case "tool": return SkyTheme.violet
        default: return SkyTheme.textSecondary
        }
    }
}

// MARK: - Floating HUD Window Controller

@MainActor
final class HUDWindowController {
    let window: NSPanel
    private let viewModel: HUDViewModel

    init(viewModel: HUDViewModel) {
        self.viewModel = viewModel
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 270),
            styleMask: [.borderless, .nonactivatingPanel],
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
        resizeAndPosition(expanded: viewModel.isExpanded, recenter: true)
    }

    func resizeAndPosition(expanded: Bool, recenter: Bool = false) {
        let targetW: CGFloat = expanded ? 632 : 572
        let targetH: CGFloat = expanded ? 330 : 66

        if recenter, let screen = NSScreen.main {
            let vf = screen.visibleFrame
            let origin = NSPoint(x: vf.midX - targetW / 2, y: vf.minY + 24)
            window.setFrame(NSRect(origin: origin, size: NSSize(width: targetW, height: targetH)), display: true, animate: true)
        } else {
            // Preserve bottom-center anchor when expanding/collapsing
            let cur = window.frame
            let newX = cur.midX - targetW / 2
            let newFrame = NSRect(x: newX, y: cur.minY, width: targetW, height: targetH)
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
        window.orderFrontRegardless()
        window.makeKey()
    }
}
