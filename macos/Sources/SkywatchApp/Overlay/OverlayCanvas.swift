import SwiftUI

struct OverlayCanvasView: View {
    @ObservedObject var store: OverlayStore

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                // Annotations (box, circle, arrow, badge)
                ForEach(store.items) { item in
                    annotationView(for: item)
                }

                // Click ripples
                ForEach(store.ripples) { ripple in
                    RippleRingView(ripple: ripple)
                }

                // Skywatch luminous cloud + pointer cursor
                if let pt = store.virtualCursor {
                    VirtualCursorView(label: store.virtualCursorLabel)
                        .position(x: pt.x + 12, y: pt.y + 12)
                        .transition(.opacity)
                }

                // High-risk confirmation gate
                if let confirm = store.pendingConfirm {
                    ConfirmOverlayView(
                        confirm: confirm,
                        screenSize: geo.size,
                        onApprove: { store.resolveConfirm(approved: true) },
                        onCancel: { store.resolveConfirm(approved: false) }
                    )
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        .ignoresSafeArea()
        .allowsHitTesting(store.pendingConfirm != nil)
    }

    @ViewBuilder
    private func annotationView(for item: OverlayItem) -> some View {
        let accent = store.colorFor(item.color)
        switch item.kind {
        case .box:
            let w = max(20, item.w ?? 80)
            let h = max(20, item.h ?? 36)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(accent.opacity(0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(accent, lineWidth: 2.5)
                            .shadow(color: accent.opacity(0.75), radius: 8)
                    )
                    .frame(width: w, height: h)
                    .position(x: item.x + w / 2, y: item.y + h / 2)

                if let label = item.label, !label.isEmpty {
                    AnnotationPill(text: label, accent: accent)
                        .position(x: item.x + w / 2, y: max(22, item.y - 16))
                }
            }

        case .circle:
            let diameter = max(36, item.w ?? 64)
            ZStack {
                PulsingCircleView(diameter: diameter, accent: accent)
                    .position(x: item.x, y: item.y)
                if let label = item.label, !label.isEmpty {
                    AnnotationPill(text: label, accent: accent)
                        .position(x: item.x, y: max(22, item.y - diameter / 2 - 18))
                }
            }

        case .arrow:
            let start = CGPoint(x: item.x, y: item.y)
            let end = CGPoint(x: item.toX ?? (item.x + 100), y: item.toY ?? (item.y + 40))
            ZStack {
                ArrowShape(start: start, end: end)
                    .stroke(accent, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
                    .shadow(color: accent.opacity(0.7), radius: 6)
                if let label = item.label, !label.isEmpty {
                    AnnotationPill(text: label, accent: accent)
                        .position(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2 - 18)
                }
            }

        case .badge:
            if let label = item.label, !label.isEmpty {
                AnnotationPill(text: label, accent: accent)
                    .position(x: item.x, y: item.y)
            }

        case .cursor, .ripple:
            EmptyView()
        }
    }
}

private struct AnnotationPill: View {
    let text: String
    let accent: Color

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold, design: .rounded))
            .foregroundColor(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule()
                    .fill(Color.black.opacity(0.82))
                    .overlay(Capsule().strokeBorder(accent.opacity(0.9), lineWidth: 1.5))
            )
            .shadow(color: Color.black.opacity(0.45), radius: 6, y: 2)
    }
}

private struct PulsingCircleView: View {
    let diameter: Double
    let accent: Color
    @State private var pulse = false

    var body: some View {
        ZStack {
            Circle()
                .stroke(accent.opacity(pulse ? 0.15 : 0.7), lineWidth: 3)
                .frame(width: diameter * (pulse ? 1.25 : 1.0), height: diameter * (pulse ? 1.25 : 1.0))
            Circle()
                .fill(accent.opacity(0.14))
                .overlay(Circle().strokeBorder(accent, lineWidth: 2.5))
                .frame(width: diameter, height: diameter)
                .shadow(color: accent.opacity(0.75), radius: 8)
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }
}

private struct ArrowShape: Shape {
    let start: CGPoint
    let end: CGPoint

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: start)
        path.addLine(to: end)

        let angle = atan2(end.y - start.y, end.x - start.x)
        let headLength: CGFloat = 14
        let spread: CGFloat = .pi / 6

        let left = CGPoint(
            x: end.x - headLength * cos(angle - spread),
            y: end.y - headLength * sin(angle - spread)
        )
        let right = CGPoint(
            x: end.x - headLength * cos(angle + spread),
            y: end.y - headLength * sin(angle + spread)
        )
        path.move(to: end)
        path.addLine(to: left)
        path.move(to: end)
        path.addLine(to: right)
        return path
    }
}

private struct RippleRingView: View {
    let ripple: RippleEffect
    @State private var expanded = false

    var body: some View {
        Circle()
            .stroke(ripple.color.opacity(expanded ? 0 : 0.9), lineWidth: expanded ? 1.5 : 3.5)
            .frame(width: expanded ? 58 : 14, height: expanded ? 58 : 14)
            .position(ripple.point)
            .onAppear {
                withAnimation(.easeOut(duration: 0.55)) {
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
                    .fill(Color(red: 0.22, green: 0.74, blue: 0.98).opacity(0.32))
                    .frame(width: 28, height: 28)
                    .blur(radius: 4)
                Image(systemName: "cursorarrow.motionlines")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [.white, Color(red: 0.35, green: 0.82, blue: 1.0)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .shadow(color: Color.cyan.opacity(0.85), radius: 5)
            }
            if let label, !label.isEmpty {
                Text(label)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.black.opacity(0.82)))
            }
        }
    }
}

private struct ConfirmOverlayView: View {
    let confirm: ConfirmRequestPayload
    let screenSize: CGSize
    let onApprove: () -> Void
    let onCancel: () -> Void

    var body: some View {
        let isHigh = confirm.risk.lowercased() == "high"
        let accent = isHigh ? Color(red: 0.98, green: 0.36, blue: 0.45) : Color(red: 0.98, green: 0.75, blue: 0.14)

        ZStack(alignment: .topLeading) {
            if let rect = confirm.targetRect {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(accent.opacity(0.16))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(accent, lineWidth: 3)
                            .shadow(color: accent.opacity(0.8), radius: 10)
                    )
                    .frame(width: max(24, rect.w), height: max(24, rect.h))
                    .position(x: rect.x + max(24, rect.w) / 2, y: rect.y + max(24, rect.h) / 2)
            }

            VStack(alignment: .leading, spacing: 10) {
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
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(accent.opacity(0.18)))
                }

                Text(confirm.actionSummary)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.92))
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.08)))

                Text(confirm.reason)
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.75))

                HStack(spacing: 10) {
                    Button(action: onCancel) {
                        Text("Cancel (Esc)")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.white)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.14)))

                    Button(action: onApprove) {
                        Text("Approve Action")
                            .font(.system(size: 12, weight: .bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.black)
                    .background(RoundedRectangle(cornerRadius: 8).fill(accent))
                }
            }
            .padding(14)
            .frame(width: 340)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color(red: 0.08, green: 0.09, blue: 0.12).opacity(0.94))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(accent.opacity(0.75), lineWidth: 1.5)
                    )
                    .shadow(color: Color.black.opacity(0.55), radius: 18, y: 8)
            )
            .position(cardPosition(screenSize: screenSize, target: confirm.targetRect))
        }
    }

    private func cardPosition(screenSize: CGSize, target: WireRect?) -> CGPoint {
        let cardW: CGFloat = 340
        let cardH: CGFloat = 190
        guard let t = target else {
            return CGPoint(x: screenSize.width / 2, y: screenSize.height * 0.35)
        }
        let idealX = min(max(cardW / 2 + 24, t.x + t.w / 2), screenSize.width - cardW / 2 - 24)
        let belowY = t.y + t.h + cardH / 2 + 18
        let aboveY = t.y - cardH / 2 - 18
        let idealY = belowY + cardH / 2 < screenSize.height - 24 ? belowY : max(cardH / 2 + 32, aboveY)
        return CGPoint(x: idealX, y: idealY)
    }
}
