import AppKit
import MiniSkydiveKit
import SwiftUI

/// Compact top-center circular status orb indicator.
/// - Left-click toggles live voice listening (start / pause).
/// - Right-click opens a native context menu (Settings, History, modes, switch style, Quit).
/// - Synthetic clicks from MiniSkydive itself pass straight through while physical user clicks hit it.
struct TopOrbIndicatorView: View {
    @ObservedObject var vm: MiniSkydiveViewModel
    var onToggleVoice: () -> Void
    var onShowContextMenu: (NSView, NSEvent) -> Void
    var onSizeChange: (CGSize) -> Void

    @State private var isHovered: Bool = false

    private let orbDiameter: CGFloat = 36
    private let orbCanvasSize: CGFloat = 56
    private let replyCardWidth: CGFloat = 340

    private enum OrbVisualState {
        case offline
        case warning
        case paused
        case listening
        case hearing
        case working
    }

    private var visualState: OrbVisualState {
        if vm.connection == .offline || vm.connection == .unreachable {
            return .offline
        }
        if vm.connection == .connected,
           !vm.permissionBannerDismissed,
           (vm.screenCaptureBlocked || vm.micCaptureBlocked || vm.accessibilityBlocked) {
            return .warning
        }
        if vm.activeTask != nil || vm.phase == .working {
            return .working
        }
        if vm.isSpeaking {
            return .hearing
        }
        return vm.liveEnabled ? .listening : .paused
    }

    private var accentColor: Color {
        switch visualState {
        case .offline: return MSDesign.rose
        case .warning: return MSDesign.amber
        case .paused: return .secondary
        case .listening: return MSDesign.emerald
        case .hearing: return MSDesign.sky
        case .working: return MSDesign.indigo
        }
    }

    private var statusTooltip: String {
        switch visualState {
        case .offline:
            return String(localized: "MiniSkydive Offline — Right-click for Settings or Reconnect")
        case .warning:
            return String(localized: "MiniSkydive needs permissions — Right-click to open Settings")
        case .paused:
            return String(localized: "Voice paused — Left-click to start, Right-click for menu")
        case .listening:
            return String(localized: "Listening — Left-click to pause, Right-click for menu")
        case .hearing:
            return String(localized: "Hearing speech — Left-click to pause, Right-click for menu")
        case .working:
            return String(localized: "Working — Left-click to stop & pause, Right-click for menu")
        }
    }

    private var activeReplyBubble: LiveBubble? {
        guard let b = vm.bubble, !b.isTranscript, !b.usesScreenCaption else { return nil }
        return b
    }

    var body: some View {
        let reply = activeReplyBubble
        VStack(alignment: .center, spacing: 6) {
            orbControl
            if let reply {
                orbReplyBubble(reply)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.horizontal, reply == nil ? 0 : 12)
        .padding(.bottom, reply == nil ? 0 : 10)
        .frame(width: reply == nil ? orbCanvasSize : replyCardWidth + 24, alignment: .top)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { onSizeChange(geo.size) }
                    .onChange(of: geo.size) { newSize in onSizeChange(newSize) }
            }
        )
        .animation(.spring(response: 0.24, dampingFraction: 0.86), value: reply?.id)
    }

    private var orbControl: some View {
        ZStack {
            // Subtle voice-reactive outer pulse when hearing speech
            if visualState == .hearing {
                Circle()
                    .stroke(MSDesign.sky.opacity(0.45), lineWidth: 2)
                    .frame(
                        width: orbDiameter + CGFloat(min(14, max(4, vm.micLevel * 18))),
                        height: orbDiameter + CGFloat(min(14, max(4, vm.micLevel * 18)))
                    )
                    .animation(.easeOut(duration: 0.12), value: vm.micLevel)
            }

            // Frosted circular orb surface
            Circle()
                .fill(.regularMaterial)
                .frame(width: orbDiameter, height: orbDiameter)
                .shadow(color: Color.black.opacity(isHovered ? 0.28 : 0.20), radius: isHovered ? 7 : 5, y: 2)

            // Tinted inner glow
            Circle()
                .fill(accentColor.opacity(visualState == .paused ? 0.08 : 0.16))
                .frame(width: orbDiameter, height: orbDiameter)

            // Crisp border or animated working arc
            if visualState == .working {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { ctx in
                    let angle = (ctx.date.timeIntervalSinceReferenceDate * 220).truncatingRemainder(dividingBy: 360)
                    Circle()
                        .stroke(accentColor.opacity(0.25), lineWidth: 1.8)
                        .frame(width: orbDiameter, height: orbDiameter)
                        .overlay(
                            Circle()
                                .trim(from: 0.0, to: 0.34)
                                .stroke(
                                    LinearGradient(
                                        colors: [MSDesign.indigo, MSDesign.sky],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    ),
                                    style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
                                )
                                .rotationEffect(.degrees(angle))
                        )
                }
            } else {
                Circle()
                    .strokeBorder(
                        accentColor.opacity(isHovered ? 0.95 : (visualState == .paused ? 0.45 : 0.80)),
                        lineWidth: isHovered ? 1.8 : 1.5
                    )
                    .frame(width: orbDiameter, height: orbDiameter)
            }

            // Center glyph / live waveform
            centerContent
        }
        .scaleEffect(isHovered ? 1.06 : 1.0)
        .animation(.spring(response: 0.22, dampingFraction: 0.78), value: isHovered)
        .frame(width: orbCanvasSize, height: orbCanvasSize)
        .overlay(
            OrbInteractionOverlay(
                tooltip: statusTooltip,
                onLeftClick: onToggleVoice,
                onRightClick: onShowContextMenu,
                onHoverChange: { hovering in isHovered = hovering }
            )
        )
    }

    private func orbReplyBubble(_ b: LiveBubble) -> some View {
        HStack(alignment: .top, spacing: 8) {
            let content = Text(b.text)
                .font(.system(size: 12.5, weight: .regular))
                .foregroundStyle(.primary)
                .lineSpacing(2.5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            if b.text.count > 180 {
                ScrollView { content }
                    .frame(maxHeight: 150)
            } else {
                content
            }

            Button { vm.dismissBubble() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(Color.primary.opacity(0.07)))
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(width: replyCardWidth)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.regularMaterial)
                .shadow(color: Color.black.opacity(0.18), radius: 8, y: 3)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(MSDesign.indigo.opacity(0.55), lineWidth: 1.2)
        )
    }

    @ViewBuilder
    private var centerContent: some View {
        switch visualState {
        case .offline:
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MSDesign.rose)
        case .warning:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MSDesign.amber)
        case .paused:
            Image(systemName: "mic.slash.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
        case .listening, .hearing:
            BarWaveform(
                speaking: visualState == .hearing,
                level: Double(vm.micLevel),
                color: accentColor
            )
            .scaleEffect(0.82)
        case .working:
            BarWaveform(
                speaking: true,
                level: max(0.35, Double(vm.micLevel)),
                color: MSDesign.sky
            )
            .scaleEffect(0.82)
        }
    }
}

/// Native AppKit hit-testing view for crisp left-click, right-click context menu, hover, and tooltip
/// inside a `.nonactivatingPanel` without triggering accidental window drags.
private struct OrbInteractionOverlay: NSViewRepresentable {
    var tooltip: String
    var onLeftClick: () -> Void
    var onRightClick: (NSView, NSEvent) -> Void
    var onHoverChange: (Bool) -> Void

    func makeNSView(context: Context) -> OrbHitNSView {
        let view = OrbHitNSView()
        view.onLeftClick = onLeftClick
        view.onRightClick = onRightClick
        view.onHoverChange = onHoverChange
        view.toolTip = tooltip
        return view
    }

    func updateNSView(_ nsView: OrbHitNSView, context: Context) {
        nsView.onLeftClick = onLeftClick
        nsView.onRightClick = onRightClick
        nsView.onHoverChange = onHoverChange
        if nsView.toolTip != tooltip {
            nsView.toolTip = tooltip
        }
    }
}

private final class OrbHitNSView: NSView {
    var onLeftClick: (() -> Void)?
    var onRightClick: ((NSView, NSEvent) -> Void)?
    var onHoverChange: ((Bool) -> Void)?

    private var tracking: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChange?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChange?(false)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            onRightClick?(self, event)
            return
        }
        onLeftClick?()
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?(self, event)
    }
}
