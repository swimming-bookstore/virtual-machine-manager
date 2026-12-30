import SwiftUI
import AppKit

// MARK: - Shared App-Wide Liquid Glass Helpers (WWDC25 Session 356, macOS 14+ fallback)

struct VMMGlassContainer<Content: View>: View {
    var spacing: CGFloat = 8
    @ViewBuilder let content: Content

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
    }
}

private struct VMMGlassCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    var cornerRadius: CGFloat = 16

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(
                    shape.strokeBorder(
                        Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09),
                        lineWidth: 0.75
                    )
                )
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.22 : 0.06), radius: 8, y: 2)
        }
    }
}

private struct VMMGlassCapsuleModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    var interactive: Bool = true
    var isCircle: Bool = false

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            if isCircle {
                content.glassEffect(interactive ? .regular.interactive() : .regular, in: .circle)
            } else {
                content.glassEffect(interactive ? .regular.interactive() : .regular, in: .capsule)
            }
        } else {
            if isCircle {
                content
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(
                        Circle().strokeBorder(
                            Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09),
                            lineWidth: 0.75
                        )
                    )
            } else {
                content
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(
                            Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.09),
                            lineWidth: 0.75
                        )
                    )
            }
        }
    }
}

/// Lightweight translucent rail trough (no nested `.glassEffect`, so the active pill's `.glassEffect` renders cleanly on top).
struct VMMGlassTabRailBackground: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Capsule()
            .fill(
                reduceTransparency
                    ? Color(nsColor: .quaternarySystemFill)
                    : (colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.065))
            )
            .overlay(
                Capsule().strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(colorScheme == .dark ? 0.22 : 0.72),
                            colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.5
                )
            )
    }
}

private struct VMMGlassTabSurfaceModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let active: Bool
    let hovered: Bool
    let id: String
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        if active {
            if #available(macOS 26.0, *), !reduceTransparency {
                content
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .glassEffectID(id, in: namespace)
            } else {
                content
                    .background(
                        Capsule()
                            .fill(
                                reduceTransparency
                                    ? AnyShapeStyle(Color(nsColor: .controlBackgroundColor))
                                    : AnyShapeStyle(.ultraThinMaterial)
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    Color.white.opacity(colorScheme == .dark ? 0.24 : 0.78),
                                    lineWidth: 0.75
                                )
                            )
                            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.34 : 0.12), radius: 5, y: 1.5)
                            .matchedGeometryEffect(id: id, in: namespace)
                    )
            }
        } else if hovered {
            content
                .background(
                    Capsule().fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06))
                )
        } else {
            content
        }
    }
}

extension View {
    func vmmGlassTabSurface(active: Bool, hovered: Bool, id: String, namespace: Namespace.ID) -> some View {
        modifier(VMMGlassTabSurfaceModifier(active: active, hovered: hovered, id: id, namespace: namespace))
    }

    func vmmGlassCard(cornerRadius: CGFloat = 16) -> some View {
        modifier(VMMGlassCardModifier(cornerRadius: cornerRadius))
    }

    func vmmGlassCapsule(interactive: Bool = true) -> some View {
        modifier(VMMGlassCapsuleModifier(interactive: interactive, isCircle: false))
    }

    func vmmGlassCircle(interactive: Bool = true) -> some View {
        modifier(VMMGlassCapsuleModifier(interactive: interactive, isCircle: true))
    }

    @ViewBuilder
    func vmmGlassButtonStyle(shape: ButtonBorderShape = .capsule) -> some View {
        if #available(macOS 26.0, *) {
            self
                .buttonStyle(.glass)
                .buttonBorderShape(shape)
        } else {
            self
                .buttonStyle(.bordered)
                .buttonBorderShape(shape)
        }
    }

    @ViewBuilder
    func vmmGlassProminentButtonStyle(shape: ButtonBorderShape = .capsule) -> some View {
        if #available(macOS 26.0, *) {
            self
                .buttonStyle(.glassProminent)
                .buttonBorderShape(shape)
        } else {
            self
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(shape)
        }
    }

    @ViewBuilder
    func vmmSoftScrollEdge() -> some View {
        if #available(macOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .all)
        } else {
            self
        }
    }

    @ViewBuilder
    func vmmHiddenWindowToolbarBackground() -> some View {
        if #available(macOS 15.0, *) {
            self.toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            self.toolbarBackground(.hidden, for: .windowToolbar)
        }
    }

    func vmmGlassInput(cornerRadius: CGFloat = 10, height: CGFloat = 30, focused: Bool = false) -> some View {
        modifier(VMMGlassInputModifier(cornerRadius: cornerRadius, height: height, focused: focused))
    }
}

private struct VMMGlassInputModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var cornerRadius: CGFloat
    var height: CGFloat
    var focused: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .textFieldStyle(.plain)
            .padding(.horizontal, 10)
            .frame(height: height)
            .background {
                if reduceTransparency {
                    shape.fill(Color(nsColor: .textBackgroundColor))
                } else {
                    shape.fill(
                        colorScheme == .dark
                            ? Color.black.opacity(0.24)
                            : Color.white.opacity(0.76)
                    )
                }
            }
            .overlay {
                shape.strokeBorder(
                    focused
                        ? Color.accentColor
                        : (colorScheme == .dark ? Color.white.opacity(0.15) : Color.black.opacity(0.11)),
                    lineWidth: focused ? 1.25 : 0.75
                )
            }
            .overlay(alignment: .top) {
                if !reduceTransparency {
                    Capsule()
                        .fill(Color.white.opacity(colorScheme == .dark ? 0.14 : 0.75))
                        .frame(height: 0.75)
                        .padding(.horizontal, max(4, cornerRadius * 0.5))
                        .padding(.top, 0.5)
                        .allowsHitTesting(false)
                }
            }
            .shadow(
                color: focused ? Color.accentColor.opacity(colorScheme == .dark ? 0.40 : 0.28) : .clear,
                radius: focused ? 4 : 0
            )
            .animation(.easeOut(duration: 0.14), value: focused)
    }
}

/// Luminous Liquid Glass linear progress bar.
struct VMMGlassProgressBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var value: Double? = nil

    @State private var phase: CGFloat = -0.45

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(
                        reduceTransparency
                            ? Color(nsColor: .quaternarySystemFill)
                            : (colorScheme == .dark ? Color.black.opacity(0.30) : Color.black.opacity(0.07))
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.07),
                            lineWidth: 0.5
                        )
                    )

                if let value {
                    let frac = min(max(value, 0), 1)
                    let fillW = max(frac > 0 ? 6 : 0, w * frac)
                    glassFill
                        .frame(width: fillW)
                } else {
                    let barW = max(36, w * 0.36)
                    glassFill
                        .frame(width: barW)
                        .offset(x: phase * (w + barW) - barW)
                        .onAppear {
                            phase = 0
                            withAnimation(.easeInOut(duration: 1.35).repeatForever(autoreverses: false)) {
                                phase = 1.05
                            }
                        }
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: 6)
    }

    @ViewBuilder
    private var glassFill: some View {
        let base = Capsule()
            .fill(
                LinearGradient(
                    colors: [
                        Color.accentColor.opacity(0.95),
                        Color.accentColor.opacity(0.76),
                        Color.accentColor.opacity(0.90)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .overlay(alignment: .top) {
                Capsule()
                    .fill(Color.white.opacity(0.55))
                    .frame(height: 1.5)
                    .padding(.horizontal, 2)
                    .padding(.top, 0.75)
            }
            .shadow(color: Color.accentColor.opacity(0.35), radius: 5, y: 0)

        if #available(macOS 26.0, *), !reduceTransparency {
            base.glassEffect(.regular.tint(.accentColor), in: .capsule)
        } else {
            base
        }
    }
}

/// Liquid Glass drag bar: translucent channel + blue tinted fill + clear glass capsule thumb.
struct VMMGlassSlider: View {
    @Binding var value: Double
    let trackRange: ClosedRange<Double>
    var allowedRange: ClosedRange<Double>? = nil
    var valueLabel: ((Double) -> String)? = nil
    var onEditingChanged: (Bool) -> Void = { _ in }

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var isDragging = false

    private var effectiveAllowed: ClosedRange<Double> {
        allowedRange ?? trackRange
    }

    private func clampValue(_ raw: Double) -> Double {
        min(max(raw, effectiveAllowed.lowerBound), effectiveAllowed.upperBound)
    }

    private func fraction(for v: Double) -> CGFloat {
        let span = max(0.0001, trackRange.upperBound - trackRange.lowerBound)
        return CGFloat(min(max((v - trackRange.lowerBound) / span, 0), 1))
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let clamped = clampValue(value)
            let frac = fraction(for: clamped)
            let thumbW: CGFloat = isDragging ? 36 : 30
            let thumbH: CGFloat = isDragging ? 22 : 18
            let travel = max(1, width - thumbW)
            let thumbCenterX = thumbW / 2 + frac * travel
            let fillWidth = max(thumbH / 2, thumbCenterX)
            let lockedFrac = effectiveAllowed.lowerBound > trackRange.lowerBound
                ? fraction(for: effectiveAllowed.lowerBound)
                : 0

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(
                        reduceTransparency
                            ? Color(nsColor: .quaternarySystemFill)
                            : (colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.065))
                    )
                    .frame(height: 8)
                    .overlay(
                        Capsule().strokeBorder(
                            colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08),
                            lineWidth: 0.5
                        )
                    )
                    .overlay(alignment: .leading) {
                        if lockedFrac > 0.005 {
                            let lockedW = max(4, thumbW / 2 + lockedFrac * travel)
                            Capsule()
                                .fill(Color.secondary.opacity(colorScheme == .dark ? 0.22 : 0.16))
                                .frame(width: lockedW, height: 8)
                        }
                    }

                activeTrackFill
                    .frame(width: min(width, fillWidth), height: 8)

                thumbView(width: thumbW, height: thumbH)
                    .offset(x: thumbCenterX - thumbW / 2)
                    .overlay(alignment: .leading) {
                        if isDragging, let valueLabel {
                            Text(valueLabel(clamped))
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .vmmGlassCapsule(interactive: false)
                                .fixedSize()
                                .offset(x: min(max(0, thumbCenterX - 28), max(0, width - 56)), y: -24)
                                .transition(.opacity.combined(with: .scale(scale: 0.9)))
                                .allowsHitTesting(false)
                        }
                    }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        guard isEnabled else { return }
                        if !isDragging {
                            withAnimation(.spring(response: 0.22, dampingFraction: 0.72)) {
                                isDragging = true
                            }
                            onEditingChanged(true)
                        }
                        let rawFrac = min(max((gesture.location.x - thumbW / 2) / travel, 0), 1)
                        let rawValue = trackRange.lowerBound + Double(rawFrac) * (trackRange.upperBound - trackRange.lowerBound)
                        value = clampValue(rawValue)
                    }
                    .onEnded { _ in
                        guard isDragging else { return }
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.78)) {
                            isDragging = false
                        }
                        onEditingChanged(false)
                    }
            )
            .opacity(isEnabled ? 1.0 : 0.45)
        }
        .frame(height: 24)
    }

    @ViewBuilder
    private var activeTrackFill: some View {
        Capsule()
            .fill(
                LinearGradient(
                    colors: [
                        Color.accentColor.opacity(0.92),
                        Color.accentColor.opacity(0.74),
                        Color.accentColor.opacity(0.88)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .overlay(alignment: .top) {
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.68), Color.white.opacity(0.18)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(height: 2.5)
                    .padding(.horizontal, 3)
                    .padding(.top, 0.75)
            }
            .overlay(
                Capsule().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.5)
            )
            .shadow(color: Color.accentColor.opacity(colorScheme == .dark ? 0.42 : 0.28), radius: 5, y: 0)
    }

    @ViewBuilder
    private func thumbView(width: CGFloat, height: CGFloat) -> some View {
        let specularOverlay = Capsule()
            .strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(isDragging ? 0.90 : 0.78),
                        colorScheme == .dark ? Color.white.opacity(0.20) : Color.black.opacity(0.14),
                        colorScheme == .dark ? Color.white.opacity(isDragging ? 0.50 : 0.32) : Color.black.opacity(0.18)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: isDragging ? 1.0 : 0.75
            )
            .overlay(alignment: .top) {
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(isDragging ? 0.82 : 0.64), .clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(height: isDragging ? 5 : 4)
                    .padding(.horizontal, 5)
                    .padding(.top, 1.5)
            }

        if #available(macOS 26.0, *), !reduceTransparency {
            Capsule()
                .fill(Color.white.opacity(isDragging ? 0.08 : 0.14))
                .frame(width: width, height: height)
                .glassEffect(.clear.interactive(), in: .capsule)
                .overlay(specularOverlay)
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.42 : 0.18), radius: isDragging ? 8 : 5, y: isDragging ? 3 : 2)
        } else {
            Capsule()
                .fill(
                    reduceTransparency
                        ? AnyShapeStyle(Color(nsColor: .controlColor))
                        : AnyShapeStyle(
                            RadialGradient(
                                colors: [
                                    Color.white.opacity(colorScheme == .dark ? 0.34 : 0.62),
                                    Color.white.opacity(colorScheme == .dark ? 0.08 : 0.20),
                                    Color.white.opacity(colorScheme == .dark ? 0.20 : 0.36)
                                ],
                                center: .top,
                                startRadius: 1,
                                endRadius: height
                            )
                        )
                )
                .frame(width: width, height: height)
                .overlay(specularOverlay)
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.42 : 0.18), radius: isDragging ? 8 : 5, y: isDragging ? 3 : 2)
        }
    }
}

// MARK: - Shared Minimal Content Layer (`VMMGroup` & Section Helpers)

struct VMMGroup<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(spacing: 0) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .quaternarySystemFill), in: shape)
        .overlay(
            shape.strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(colorScheme == .dark ? 0.15 : 0.65),
                        Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.05)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 0.5
            )
        )
        .clipShape(shape)
    }
}

struct VMMSectionHeader<Leading: View, Trailing: View>: View {
    @ViewBuilder let leading: Leading
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(spacing: 6) {
            leading
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 22)
    }
}

struct VMMSection<Header: View, Content: View>: View {
    let header: Header
    var footer: String? = nil
    let content: Content

    init(footer: String? = nil, @ViewBuilder header: () -> Header, @ViewBuilder content: () -> Content) {
        self.header = header()
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            VMMGroup { content }
            if let footer {
                Text(footer)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

extension VMMSection where Header == EmptyView {
    init(footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(footer: footer, header: { EmptyView() }, content: content)
    }
}

extension VMMSection {
    init<Trailing: View>(
        _ title: String,
        footer: String? = nil,
        @ViewBuilder trailing: () -> Trailing,
        @ViewBuilder content: () -> Content
    ) where Header == VMMSectionHeader<VMMSectionTitle, Trailing> {
        self.init(footer: footer, header: {
            VMMSectionHeader(leading: { VMMSectionTitle(title) }, trailing: trailing)
        }, content: content)
    }

    init(_ title: String, footer: String? = nil, @ViewBuilder content: () -> Content)
    where Header == VMMSectionHeader<VMMSectionTitle, EmptyView> {
        self.init(title, footer: footer, trailing: { EmptyView() }, content: content)
    }
}

struct VMMSectionTitle: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
    }
}

struct VMMRowDivider: View {
    var leadingInset: CGFloat = 12

    var body: some View {
        Divider()
            .padding(.leading, leadingInset)
            .padding(.trailing, 12)
    }
}

struct VMMRow<Trailing: View>: View {
    var systemImage: String? = nil
    let title: String
    var value: String? = nil
    var monospaced: Bool = false
    var help: String? = nil
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 10) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
            }
            Text(title)
                .font(monospaced ? .system(size: 12, design: .monospaced) : .system(size: 13))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(help ?? title)
            Spacer(minLength: 8)
            if let value {
                Text(value)
                    .font(.system(size: 13))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            trailing
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 36)
        .contentShape(Rectangle())
    }
}

extension VMMRow where Trailing == EmptyView {
    init(systemImage: String? = nil, title: String, value: String? = nil, monospaced: Bool = false, help: String? = nil) {
        self.init(systemImage: systemImage, title: title, value: value, monospaced: monospaced, help: help, trailing: { EmptyView() })
    }
}

struct VMMRowIconButton: View {
    let systemImage: String
    let help: String
    var destructive: Bool = false
    var disabled: Bool = false
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(
                    disabled
                        ? AnyShapeStyle(.tertiary)
                        : (hovered ? (destructive ? AnyShapeStyle(Color.red) : AnyShapeStyle(.primary)) : AnyShapeStyle(.secondary))
                )
                .frame(width: 24, height: 24)
                .background {
                    if hovered && !disabled {
                        if destructive {
                            Circle()
                                .fill(Color.red.opacity(0.16))
                                .overlay(Circle().strokeBorder(Color.red.opacity(0.35), lineWidth: 0.5))
                        } else {
                            Circle()
                                .fill(Color.primary.opacity(0.08))
                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                        }
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.borderless)
        .disabled(disabled)
        .onHover { isHovering in withAnimation(.easeOut(duration: 0.12)) { hovered = isHovering } }
        .help(help)
        .accessibilityLabel(help)
    }
}

struct VMMBarIconButton: View {
    let systemImage: String
    let help: String
    var disabled: Bool = false
    var size: CGFloat = 26
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(
                    disabled
                        ? AnyShapeStyle(.tertiary)
                        : (hovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.primary.opacity(0.85)))
                )
                .frame(width: size, height: size)
                .vmmGlassCircle(interactive: !disabled)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { isHovering in withAnimation(.easeOut(duration: 0.12)) { hovered = isHovering } }
        .help(help)
        .accessibilityLabel(help)
    }
}

struct VMMHeaderAddButton: View {
    let help: String
    var active: Bool = false
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: active ? "xmark" : "plus")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(disabled ? .tertiary : .secondary)
                .frame(width: 24, height: 24)
                .vmmGlassCircle(interactive: !disabled)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(active ? "Cancel" : help)
        .accessibilityLabel(active ? "Cancel" : help)
    }
}

enum VMMHeroStatusTone: Equatable {
    case neutral
    case accent
    case success
    case warning

    var color: Color? {
        switch self {
        case .neutral: return nil
        case .accent: return .accentColor
        case .success: return .green
        case .warning: return .orange
        }
    }
}

struct VMMHeroStatusCard<Trailing: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    var tone: VMMHeroStatusTone = .neutral
    let title: String
    var subtitle: String? = nil
    var progress: Double? = nil
    var indeterminate: Bool = false
    @ViewBuilder var trailing: Trailing

    private var isBusy: Bool { progress != nil || indeterminate }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 7) {
                        if let dotColor = tone.color, !isBusy {
                            Circle()
                                .fill(dotColor)
                                .frame(width: 7, height: 7)
                        }
                        Text(title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                trailing
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            if isBusy {
                Divider()
                    .padding(.horizontal, 14)

                Group {
                    if let progress {
                        VMMGlassProgressBar(value: min(max(progress, 0), 1))
                    } else {
                        VMMGlassProgressBar(value: nil)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .quaternarySystemFill), in: shape)
        .overlay(
            shape.strokeBorder(
                isBusy
                    ? AnyShapeStyle(Color.accentColor.opacity(colorScheme == .dark ? 0.34 : 0.26))
                    : AnyShapeStyle(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(colorScheme == .dark ? 0.15 : 0.65),
                                Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.05)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    ),
                lineWidth: isBusy ? 0.75 : 0.5
            )
        )
        .clipShape(shape)
    }
}

struct VMMPatternPrefixBadge: View {
    @Environment(\.colorScheme) private var colorScheme
    let prefix: String

    private var color: Color {
        switch prefix {
        case "R": return .accentColor
        case "+": return .green
        case "-": return .red
        case "!": return .orange
        default: return .secondary
        }
    }

    var body: some View {
        Text(prefix)
            .font(.system(size: 10.5, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .frame(width: 20, height: 18)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(color.opacity(colorScheme == .dark ? 0.18 : 0.13))
            )
    }
}

// MARK: - E2E Control Hit-Test Anchor (`VMMWindowHitProbe`)

/// Transparent, hit-test-inert `NSView` marker exposing exact `NSWindow` coordinates of SwiftUI controls to E2E tests.
struct VMMWindowHitProbe: NSViewRepresentable {
    let id: String

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.identifier = NSUserInterfaceItemIdentifier(id)
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        if nsView.identifier?.rawValue != id {
            nsView.identifier = NSUserInterfaceItemIdentifier(id)
        }
    }

    final class ProbeView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

// MARK: - Iconless Native Confirmation Sheet (`VMMConfirmationSheet`)

struct VMMConfirmationSheet: View {
    let title: String
    let message: String
    let confirmTitle: String
    var destructive: Bool = true
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Text(title)
                .font(.system(size: 13.5, weight: .bold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 8)

            HStack(spacing: 8) {
                Button(action: onCancel) {
                    Text("Cancel")
                        .frame(maxWidth: .infinity)
                }
                .vmmGlassButtonStyle()
                .controlSize(.large)
                .keyboardShortcut(.cancelAction)
                .background(VMMWindowHitProbe(id: "vmm-confirm-cancel"))

                Button(action: onConfirm) {
                    Text(confirmTitle)
                        .frame(maxWidth: .infinity)
                }
                .vmmGlassProminentButtonStyle()
                .tint(destructive ? .red : nil)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .background(VMMWindowHitProbe(id: "vmm-confirm-action"))
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 18)
        .padding(.bottom, 16)
        .frame(width: 272)
        .background(VMMWindowHitProbe(id: "vmm-confirm-sheet"))
    }
}

extension View {
    func vmmConfirmationSheet(
        _ title: String,
        isPresented: Binding<Bool>,
        message: String,
        confirmTitle: String,
        destructive: Bool = true,
        onCancel: (() -> Void)? = nil,
        onConfirm: @escaping () -> Void
    ) -> some View {
        self.background(
            EmptyView()
                .sheet(isPresented: isPresented) {
                    VMMConfirmationSheet(
                        title: title,
                        message: message,
                        confirmTitle: confirmTitle,
                        destructive: destructive,
                        onCancel: {
                            isPresented.wrappedValue = false
                            onCancel?()
                        },
                        onConfirm: {
                            isPresented.wrappedValue = false
                            onConfirm()
                        }
                    )
                }
        )
    }

    func vmmConfirmationSheet<Item>(
        presenting item: Binding<Item?>,
        title: @escaping (Item) -> String,
        message: @escaping (Item) -> String,
        confirmTitle: String,
        destructive: Bool = true,
        onConfirm: @escaping (Item) -> Void
    ) -> some View {
        self.background(
            EmptyView()
                .sheet(
                    isPresented: Binding(
                        get: { item.wrappedValue != nil },
                        set: { if !$0 { item.wrappedValue = nil } }
                    )
                ) {
                    if let current = item.wrappedValue {
                        VMMConfirmationSheet(
                            title: title(current),
                            message: message(current),
                            confirmTitle: confirmTitle,
                            destructive: destructive,
                            onCancel: {
                                item.wrappedValue = nil
                            },
                            onConfirm: {
                                let target = current
                                item.wrappedValue = nil
                                onConfirm(target)
                            }
                        )
                    }
                }
        )
    }

    func vmmNoticeSheet<Item>(
        presenting item: Binding<Item?>,
        title: @escaping (Item) -> String,
        message: @escaping (Item) -> String,
        buttonTitle: String = "OK"
    ) -> some View {
        self.background(
            EmptyView()
                .sheet(
                    isPresented: Binding(
                        get: { item.wrappedValue != nil },
                        set: { if !$0 { item.wrappedValue = nil } }
                    )
                ) {
                    if let current = item.wrappedValue {
                        VMMNoticeSheet(
                            title: title(current),
                            message: message(current),
                            buttonTitle: buttonTitle,
                            onDismiss: {
                                item.wrappedValue = nil
                            }
                        )
                    }
                }
        )
    }
}

struct VMMNoticeSheet: View {
    let title: String
    let message: String
    var buttonTitle: String = "OK"
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Text(title)
                .font(.system(size: 13.5, weight: .bold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 8)

            Button(action: onDismiss) {
                Text(buttonTitle)
                    .frame(maxWidth: .infinity)
            }
            .vmmGlassProminentButtonStyle()
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
            .background(VMMWindowHitProbe(id: "vmm-notice-ok"))
        }
        .padding(.horizontal, 18)
        .padding(.top, 18)
        .padding(.bottom, 16)
        .frame(width: 272)
        .background(VMMWindowHitProbe(id: "vmm-confirm-sheet"))
    }
}


