import SwiftUI

struct OverlayCanvasView: View {
    @ObservedObject var store: OverlayStore
    let displayRect: CGRect
    let isPrimaryDisplay: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Subtle ambient edge glow (peripheral awareness when Skywatch is live)
            if isPrimaryDisplay && store.edgeState != "idle" {
                AmbientEdgeGlow(edgeState: store.edgeState)
                    .transition(.opacity)
            }

            // Optional spotlight focus dim for Guide mode
            ForEach(localItems.filter { $0.kind == .spotlight }) { item in
                SpotlightDimView(
                    hole: CGRect(
                        x: item.x - displayRect.origin.x,
                        y: item.y - displayRect.origin.y,
                        width: max(32, item.w ?? 120),
                        height: max(28, item.h ?? 44)
                    ),
                    accent: SkyTheme.color(for: item.color)
                )
            }

            // Standard annotations (box, circle, arrow, badge)
            ForEach(localItems.filter { $0.kind != .spotlight }) { item in
                annotationView(for: item)
            }

            // Click ripples on this display
            ForEach(localRipples) { ripple in
                RippleRingView(
                    point: toLocal(ripple.point),
                    color: ripple.color
                )
            }

            // Skywatch luminous cloud + pointer cursor
            if let pt = store.virtualCursor, displayRect.contains(pt) {
                let localPt = toLocal(pt)
                VirtualCursorView(label: store.virtualCursorLabel)
                    .position(x: localPt.x + 12, y: localPt.y + 12)
                    .transition(.opacity)
            }

            // High-risk confirmation gate (only on target display)
            if let confirm = store.pendingConfirm, shouldShowOnThisDisplay(targetRect: confirm.targetRect) {
                ConfirmOverlayView(
                    confirm: confirm,
                    displayRect: displayRect,
                    onApprove: { store.resolveConfirm(approved: true) },
                    onCancel: { store.resolveConfirm(approved: false) }
                )
            }

            // Skyfall-style per-app first-time authorization gate
            if let auth = store.pendingAppAuth, shouldShowOnThisDisplay(targetRect: auth.targetRect) {
                AppAuthOverlayView(
                    request: auth,
                    displayRect: displayRect,
                    onDecision: { decision in store.resolveAppAuth(decision: decision) }
                )
            }
        }
        .frame(width: displayRect.width, height: displayRect.height, alignment: .topLeading)
        .ignoresSafeArea()
        .allowsHitTesting(store.pendingConfirm != nil || store.pendingAppAuth != nil)
    }

    private var localItems: [OverlayItem] {
        store.items.filter { item in
            let pt = CGPoint(x: item.x, y: item.y)
            return displayRect.insetBy(dx: -120, dy: -120).contains(pt)
        }
    }

    private var localRipples: [RippleEffect] {
        store.ripples.filter { displayRect.contains($0.point) }
    }

    private func shouldShowOnThisDisplay(targetRect: WireRect?) -> Bool {
        if let rect = targetRect {
            let center = CGPoint(x: rect.x + rect.w / 2, y: rect.y + rect.h / 2)
            return displayRect.contains(center)
        }
        return isPrimaryDisplay
    }

    private func toLocal(_ globalPoint: CGPoint) -> CGPoint {
        CGPoint(x: globalPoint.x - displayRect.origin.x, y: globalPoint.y - displayRect.origin.y)
    }

    @ViewBuilder
    private func annotationView(for item: OverlayItem) -> some View {
        let accent = SkyTheme.color(for: item.color)
        let lx = item.x - displayRect.origin.x
        let ly = item.y - displayRect.origin.y

        switch item.kind {
        case .box:
            let w = max(24, item.w ?? 88)
            let h = max(24, item.h ?? 36)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(accent.opacity(0.13))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(accent, lineWidth: 2.5)
                            .shadow(color: accent.opacity(0.8), radius: 9)
                    )
                    .frame(width: w, height: h)
                    .position(x: lx + w / 2, y: ly + h / 2)

                if let label = item.label, !label.isEmpty {
                    AnnotationPill(text: label, stepNumber: item.stepNumber, accent: accent)
                        .position(x: clampX(lx + w / 2, margin: 110), y: max(26, ly - 18))
                }
            }

        case .circle:
            let diameter = max(40, item.w ?? 68)
            ZStack {
                PulsingCircleView(diameter: diameter, accent: accent)
                    .position(x: lx, y: ly)
                if let label = item.label, !label.isEmpty {
                    AnnotationPill(text: label, stepNumber: item.stepNumber, accent: accent)
                        .position(x: clampX(lx, margin: 110), y: max(26, ly - diameter / 2 - 20))
                }
            }

        case .arrow:
            let start = CGPoint(x: lx, y: ly)
            let end = CGPoint(
                x: (item.toX ?? (item.x + 100)) - displayRect.origin.x,
                y: (item.toY ?? (item.y + 40)) - displayRect.origin.y
            )
            ZStack {
                CurvedArrowShape(start: start, end: end)
                    .stroke(accent, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
                    .shadow(color: accent.opacity(0.75), radius: 7)
                if let label = item.label, !label.isEmpty {
                    AnnotationPill(text: label, stepNumber: item.stepNumber, accent: accent)
                        .position(x: clampX((start.x + end.x) / 2, margin: 90), y: max(26, (start.y + end.y) / 2 - 22))
                }
            }

        case .badge:
            if let label = item.label, !label.isEmpty {
                AnnotationPill(text: label, stepNumber: item.stepNumber, accent: accent)
                    .position(x: clampX(lx, margin: 110), y: max(26, ly))
            }

        case .cursor, .ripple, .spotlight:
            EmptyView()
        }
    }

    private func clampX(_ x: Double, margin: Double) -> Double {
        min(max(margin, x), Double(displayRect.width) - margin)
    }
}

private struct AmbientEdgeGlow: View {
    let edgeState: String
    @State private var breathe = false

    private var edgeColor: Color {
        switch edgeState {
        case "guiding": return SkyTheme.emerald
        case "confirming": return SkyTheme.amber
        case "acting": return SkyTheme.sky
        default: return SkyTheme.sky.opacity(0.7)
        }
    }

    var body: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(
                LinearGradient(
                    colors: [
                        edgeColor.opacity(breathe ? 0.55 : 0.28),
                        edgeColor.opacity(breathe ? 0.22 : 0.45),
                        edgeColor.opacity(breathe ? 0.55 : 0.28)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 3
            )
            .shadow(color: edgeColor.opacity(breathe ? 0.45 : 0.2), radius: 14)
            .ignoresSafeArea()
            .onAppear {
                withAnimation(.easeInOut(duration: 1.8).repeatForever(autoreverses: true)) {
                    breathe = true
                }
            }
    }
}

private struct SpotlightDimView: View {
    let hole: CGRect
    let accent: Color

    var body: some View {
        Canvas { ctx, size in
            var path = Path(CGRect(origin: .zero, size: size))
            let holePath = Path(roundedRect: hole.insetBy(dx: -6, dy: -6), cornerRadius: 12)
            path.addPath(holePath)
            ctx.fill(path, with: .color(Color.black.opacity(0.36)), style: FillStyle(eoFill: true))
            ctx.stroke(holePath, with: .color(accent), lineWidth: 2.5)
        }
        .ignoresSafeArea()
    }
}

private struct AnnotationPill: View {
    let text: String
    let stepNumber: Int?
    let accent: Color

    var body: some View {
        HStack(spacing: 6) {
            if let num = stepNumber {
                Text("\(num)")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundColor(.black)
                    .frame(width: 17, height: 17)
                    .background(Circle().fill(accent))
            }
            Text(text)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundColor(.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            Capsule()
                .fill(Color(red: 0.06, green: 0.07, blue: 0.11).opacity(0.88))
                .overlay(Capsule().strokeBorder(accent.opacity(0.85), lineWidth: 1.4))
        )
        .shadow(color: Color.black.opacity(0.45), radius: 8, y: 3)
    }
}

private struct PulsingCircleView: View {
    let diameter: Double
    let accent: Color
    @State private var pulse = false

    var body: some View {
        ZStack {
            Circle()
                .stroke(accent.opacity(pulse ? 0.12 : 0.72), lineWidth: 3)
                .frame(width: diameter * (pulse ? 1.28 : 1.0), height: diameter * (pulse ? 1.28 : 1.0))
            Circle()
                .fill(accent.opacity(0.14))
                .overlay(Circle().strokeBorder(accent, lineWidth: 2.5))
                .frame(width: diameter, height: diameter)
                .shadow(color: accent.opacity(0.75), radius: 9)
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }
}

private struct CurvedArrowShape: Shape {
    let start: CGPoint
    let end: CGPoint

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let mid = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
        let dx = end.x - start.x
        let dy = end.y - start.y
        let control = CGPoint(x: mid.x - dy * 0.16, y: mid.y + dx * 0.16)

        path.move(to: start)
        path.addQuadCurve(to: end, control: control)

        let angle = atan2(end.y - control.y, end.x - control.x)
        let headLength: CGFloat = 14
        let spread: CGFloat = .pi / 6
        let left = CGPoint(x: end.x - headLength * cos(angle - spread), y: end.y - headLength * sin(angle - spread))
        let right = CGPoint(x: end.x - headLength * cos(angle + spread), y: end.y - headLength * sin(angle + spread))

        path.move(to: end)
        path.addLine(to: left)
        path.move(to: end)
        path.addLine(to: right)
        return path
    }
}

private struct RippleRingView: View {
    let point: CGPoint
    let color: Color
    @State private var expanded = false

    var body: some View {
        Circle()
            .stroke(color.opacity(expanded ? 0 : 0.92), lineWidth: expanded ? 1.2 : 3.5)
            .frame(width: expanded ? 62 : 14, height: expanded ? 62 : 14)
            .position(point)
            .onAppear {
                withAnimation(.easeOut(duration: 0.52)) {
                    expanded = true
                }
            }
    }
}

private struct VirtualCursorView: View {
    let label: String?

    var body: some View {
        HStack(spacing: 6) {
            ZStack {
                Circle()
                    .fill(SkyTheme.sky.opacity(0.36))
                    .frame(width: 30, height: 30)
                    .blur(radius: 5)
                Image(systemName: "cursorarrow.motionlines")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [.white, SkyTheme.sky],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .shadow(color: SkyTheme.sky.opacity(0.9), radius: 6)
            }
            if let label, !label.isEmpty {
                Text(label)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.black.opacity(0.84)))
            }
        }
    }
}

private struct ConfirmOverlayView: View {
    let confirm: ConfirmRequestPayload
    let displayRect: CGRect
    let onApprove: () -> Void
    let onCancel: () -> Void

    var body: some View {
        let isHigh = confirm.risk.lowercased() == "high"
        let accent = isHigh ? SkyTheme.rose : SkyTheme.amber

        ZStack(alignment: .topLeading) {
            if let rect = confirm.targetRect {
                let lx = rect.x - displayRect.origin.x
                let ly = rect.y - displayRect.origin.y
                let w = max(24, rect.w)
                let h = max(24, rect.h)
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(accent.opacity(0.18))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(accent, lineWidth: 3)
                            .shadow(color: accent.opacity(0.85), radius: 12)
                    )
                    .frame(width: w, height: h)
                    .position(x: lx + w / 2, y: ly + h / 2)
            }

            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 8) {
                    Image(systemName: isHigh ? "exclamationmark.shield.fill" : "hand.raised.fill")
                        .foregroundColor(accent)
                        .font(.system(size: 16, weight: .bold))
                    Text(confirm.title)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(.white)
                    Spacer()
                    Text(confirm.risk.uppercased())
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(accent.opacity(0.18)))
                }

                Text(confirm.actionSummary)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.94))
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.08)))

                Text(confirm.reason)
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.76))
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    Button(action: onCancel) {
                        Text("Cancel (Esc)")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.escape, modifiers: [])
                    .foregroundColor(.white)
                    .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.14)))

                    Button(action: onApprove) {
                        Text("Approve (Return)")
                            .font(.system(size: 12, weight: .bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.return, modifiers: [])
                    .foregroundColor(.black)
                    .background(RoundedRectangle(cornerRadius: 9).fill(accent))
                }
            }
            .padding(16)
            .frame(width: 356)
            .background(
                ZStack {
                    VisualEffectBlur(material: .hudWindow)
                    Color(red: 0.06, green: 0.07, blue: 0.11).opacity(0.76)
                }
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(accent.opacity(0.8), lineWidth: 1.5)
                )
                .shadow(color: Color.black.opacity(0.55), radius: 22, y: 10)
            )
            .position(cardPosition(target: confirm.targetRect))
        }
    }

    private func cardPosition(target: WireRect?) -> CGPoint {
        let cardW: CGFloat = 356
        let cardH: CGFloat = 200
        let w = displayRect.width
        let h = displayRect.height
        guard let t = target else {
            return CGPoint(x: w / 2, y: h * 0.36)
        }
        let lx = t.x - displayRect.origin.x
        let ly = t.y - displayRect.origin.y
        let idealX = min(max(cardW / 2 + 24, lx + t.w / 2), w - cardW / 2 - 24)
        let belowY = ly + t.h + cardH / 2 + 18
        let aboveY = ly - cardH / 2 - 18
        let idealY = belowY + cardH / 2 < h - 24 ? belowY : max(cardH / 2 + 32, aboveY)
        return CGPoint(x: idealX, y: idealY)
    }
}

private struct AppAuthOverlayView: View {
    let request: AppAuthRequestPayload
    let displayRect: CGRect
    let onDecision: (String) -> Void

    var body: some View {
        let accent = SkyTheme.sky

        ZStack(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 9) {
                    Image(systemName: "checkmark.shield.fill")
                        .foregroundColor(accent)
                        .font(.system(size: 17, weight: .bold))
                    VStack(alignment: .leading, spacing: 1) {
                        Text("首次操控应用授权")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.white)
                        Text(request.bundleId.isEmpty ? request.appName : "\(request.appName) · \(request.bundleId)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.white.opacity(0.68))
                            .lineLimit(1)
                    }
                    Spacer()
                }

                Text(request.actionSummary)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.94))
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.08)))

                Text("允许 Skywatch 操作「\(request.appName)」吗？可在偏好设置 → 隐私与白名单中随时撤销。")
                    .font(.system(size: 11.5))
                    .foregroundColor(.white.opacity(0.75))
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    Button(action: { onDecision("allow_once") }) {
                        Text("本次允许")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.white)
                    .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.16)))

                    Button(action: { onDecision("always_allow") }) {
                        Text("始终允许")
                            .font(.system(size: 12, weight: .bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.return, modifiers: [])
                    .foregroundColor(.black)
                    .background(RoundedRectangle(cornerRadius: 9).fill(accent))

                    Button(action: { onDecision("guide_only") }) {
                        Text("仅引导")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(SkyTheme.emerald)
                    .background(RoundedRectangle(cornerRadius: 9).fill(SkyTheme.emerald.opacity(0.18)))
                }

                HStack {
                    Spacer()
                    Button(action: { onDecision("deny") }) {
                        Text("取消本次操作 (Esc)")
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(0.62))
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.escape, modifiers: [])
                }
            }
            .padding(16)
            .frame(width: 396)
            .background(
                ZStack {
                    VisualEffectBlur(material: .hudWindow)
                    Color(red: 0.06, green: 0.07, blue: 0.11).opacity(0.82)
                }
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(accent.opacity(0.8), lineWidth: 1.5)
                )
                .shadow(color: Color.black.opacity(0.55), radius: 24, y: 10)
            )
            .position(CGPoint(x: displayRect.width / 2, y: displayRect.height * 0.36))
        }
    }
}
