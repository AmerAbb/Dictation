import AppKit
import SwiftUI

/// Where the listening indicator lives. Text fields cluster at the bottom of windows, so the
/// indicator stays at the top: grown out of the notch where there is one, otherwise as a
/// translucent pill under the menu bar.
enum OverlayPlacement: Equatable {
    /// The notch's rect in screen coordinates.
    case notch(NSRect)
    case floating

    static func on(_ screen: NSScreen) -> Self {
        guard screen.safeAreaInsets.top > 0,
              let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea,
              right.minX > left.maxX else { return .floating }
        let height = screen.safeAreaInsets.top
        return .notch(NSRect(x: left.maxX, y: screen.frame.maxY - height, width: right.minX - left.maxX, height: height))
    }
}

@MainActor
@Observable
final class ListeningOverlayModel {
    var isExpanded = false
}

@MainActor
final class ListeningOverlay {
    static let wingWidth: CGFloat = 46
    static let floatingSize = NSSize(width: 96, height: 30)

    private var panel: ListeningPanel?
    private var placement: OverlayPlacement?
    private let model = ListeningOverlayModel()
    private var generation = 0

    func show(appState: AppState) {
        generation += 1
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let placement = OverlayPlacement.on(screen)
        let panel = self.panel ?? makePanel()
        let wasVisible = panel.isVisible && model.isExpanded
        if placement != self.placement {
            self.placement = placement
            let host = NSHostingView(rootView: ListeningIndicator(appState: appState, model: model, placement: placement))
            // The panel's frame is set by hand. Left at the default, the hosting view re-derives the
            // window's min/max size on every audio-level tick, from inside the constraints pass, and
            // AppKit throws once the passes outnumber the panel's few views.
            host.sizingOptions = []
            panel.contentView = host
        }
        panel.setFrame(frame(for: placement, on: screen), display: true)
        panel.orderFrontRegardless()
        guard !wasVisible else { return }
        model.isExpanded = false
        // Let the collapsed state render first so the indicator grows out of the notch.
        DispatchQueue.main.async { [model] in
            withAnimation(.spring(response: 0.32, dampingFraction: 0.78)) { model.isExpanded = true }
        }
    }

    func hide() {
        guard let panel, panel.isVisible else { return }
        generation += 1
        let hiding = generation
        withAnimation(.easeIn(duration: 0.18)) { model.isExpanded = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
            guard let self, self.generation == hiding else { return }
            self.panel?.orderOut(nil)
        }
    }

    private func frame(for placement: OverlayPlacement, on screen: NSScreen) -> NSRect {
        switch placement {
        case .notch(let notch):
            return notch.insetBy(dx: -Self.wingWidth, dy: 0)
        case .floating:
            let visible = screen.visibleFrame
            return NSRect(x: visible.midX - Self.floatingSize.width / 2, y: visible.maxY - Self.floatingSize.height - 8,
                          width: Self.floatingSize.width, height: Self.floatingSize.height)
        }
    }

    private func makePanel() -> ListeningPanel {
        let panel = ListeningPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        // Above the menu bar, so the notch wings are not drawn underneath it.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        self.panel = panel
        return panel
    }
}

private final class ListeningPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    // Borderless windows are otherwise pushed below the menu bar, away from the notch.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

struct ListeningIndicator: View {
    let appState: AppState
    let model: ListeningOverlayModel
    let placement: OverlayPlacement

    private var isError: Bool {
        if case .error = appState.state { return true }
        return false
    }

    var body: some View {
        Group {
            switch placement {
            case .notch(let notch): notchBody(notch)
            case .floating: floatingBody
            }
        }
        .accessibilityLabel(appState.isRecording ? "Listening — microphone audio level" : "Finishing dictation")
    }

    private var level: Float { appState.audioLevels.last ?? 0 }

    /// Black like the notch, so collapsed it is invisible and expanded it reads as the notch widening.
    private func notchBody(_ notch: NSRect) -> some View {
        let wing = model.isExpanded ? ListeningOverlay.wingWidth : 0
        let tint: Color = isError ? .red : appState.isRecording ? .white : .white.opacity(0.45)
        let half = StationaryWaveform.bars.count / 2
        return HStack(spacing: 0) {
            StationaryWaveform(bars: StationaryWaveform.bars.prefix(half), level: level, tint: tint, maxHeight: 16)
                .frame(width: wing)
            Color.clear.frame(width: notch.width)
            StationaryWaveform(bars: StationaryWaveform.bars.suffix(half), level: level, tint: tint, maxHeight: 16)
                .frame(width: wing)
        }
        .opacity(model.isExpanded ? 1 : 0)
        .frame(height: notch.height)
        .background(.black, in: NotchShape(bottomRadius: 10))
        .clipped()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var floatingBody: some View {
        let tint: Color = isError ? .red : appState.isRecording ? .primary : .secondary
        return StationaryWaveform(bars: StationaryWaveform.bars[...], level: level, tint: tint, maxHeight: 18)
            .padding(.horizontal, 16)
            .frame(width: ListeningOverlay.floatingSize.width, height: ListeningOverlay.floatingSize.height)
            .modifier(TranslucentCapsule())
            .scaleEffect(model.isExpanded ? 1 : 0.85)
            .opacity(model.isExpanded ? 1 : 0)
    }
}

/// Square top edge flush with the screen; rounded bottom corners like the notch itself.
private struct NotchShape: Shape {
    let bottomRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        let radius = min(bottomRadius, rect.width / 2, rect.height)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - radius))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - radius, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + radius, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - radius), control: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

private struct TranslucentCapsule: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.glassEffect(.regular, in: Capsule())
        } else {
            content
                .background(BehindWindowBlur().clipShape(Capsule()))
                .overlay { Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5) }
        }
    }
}

private struct BehindWindowBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

private struct StationaryWaveform: View {
    let bars: ArraySlice<Bar>
    let level: Float
    let tint: Color
    let maxHeight: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    struct Bar: Identifiable {
        let id = UUID()
        let strength: CGFloat
    }

    // Created once: each bar keeps its position and identity across microphone updates.
    static let bars: [Bar] = [CGFloat](arrayLiteral:
        0.22, 0.36, 0.55, 0.4, 0.72, 0.95, 0.64, 1, 0.8,
        0.8, 1, 0.64, 0.95, 0.72, 0.4, 0.55, 0.36, 0.22
    ).map { Bar(strength: $0) }

    var body: some View {
        let amplitude = CGFloat(min(1, pow(max(0, level), 0.65) * 1.2))
        HStack(alignment: .center, spacing: 1) {
            ForEach(bars) { bar in
                Capsule()
                    .fill(tint)
                    .frame(width: 2.3, height: max(3, amplitude * bar.strength * maxHeight))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: level)
    }
}
