import AppKit
import KeyStreamCore
import SwiftUI

@MainActor
public final class CaptionHUDViewModel: ObservableObject {
    @Published public var state: HUDState = .hidden

    public init() {}
}

public struct CaptionBarView: View {
    @ObservedObject var viewModel: CaptionHUDViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    public init(viewModel: CaptionHUDViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        Group {
            switch viewModel.state {
            case .hidden:
                EmptyView()
            case let .waking(message):
                statusPill(
                    icon: "waveform",
                    iconColor: .secondary,
                    text: message,
                    trailingHint: "Esc cancels (passes through)",
                    isWarning: false
                )
            case let .listening(confirmed, volatile, level, countdown):
                streamingBar(
                    confirmed: confirmed,
                    volatile: volatile,
                    audioLevel: level,
                    countdownSeconds: countdown,
                    isFinalizing: false
                )
            case let .finalizing(confirmed, volatile):
                streamingBar(
                    confirmed: confirmed,
                    volatile: volatile,
                    audioLevel: 0,
                    countdownSeconds: nil,
                    isFinalizing: true
                )
            case let .copied(message):
                compactToast(icon: "checkmark.circle.fill", tint: .green, text: message)
            case let .empty(message):
                compactToast(icon: "mic.slash", tint: .secondary, text: message)
            case let .error(message):
                compactToast(icon: "exclamationmark.triangle.fill", tint: .orange, text: message)
            case let .permission(message):
                compactToast(icon: "lock.shield", tint: .orange, text: message)
            }
        }
        .animation(reduceMotion ? .none : .easeOut(duration: 0.14), value: viewModel.state)
    }

    private func streamingBar(
        confirmed: String,
        volatile: String,
        audioLevel: Float,
        countdownSeconds: Int?,
        isFinalizing: Bool
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            AudioLevelDot(level: audioLevel, isFinalizing: isFinalizing, reduceMotion: reduceMotion)

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        transcriptText(confirmed: confirmed, volatile: volatile, isFinalizing: isFinalizing)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id("bottom-anchor")
                    }
                }
                .frame(minHeight: 24, maxHeight: 48)
                .onChange(of: confirmed + volatile) { _, _ in
                    proxy.scrollTo("bottom-anchor", anchor: .bottom)
                }
            }

            if let countdownSeconds {
                Text(formatCountdown(countdownSeconds))
                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.16), in: Capsule())
            } else {
                Text(isFinalizing ? "Finalizing…" : "Esc cancels (passes through)")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: KeyStreamConstants.maxHUDWidthPoints)
        .background(hudBackground)
        .overlay(hudBorder(tint: nil))
        .shadow(color: .black.opacity(0.28), radius: 16, y: 6)
    }

    @ViewBuilder
    private func transcriptText(confirmed: String, volatile: String, isFinalizing: Bool) -> some View {
        if confirmed.isEmpty && volatile.isEmpty {
            Text(isFinalizing ? "Finalizing…" : "Listening…")
                .font(.system(.body, design: .default))
                .foregroundStyle(.secondary)
        } else {
            let confirmedPart = Text(confirmed)
                .font(.system(.body, design: .default))
                .foregroundColor(.primary)
            let separator = (!confirmed.isEmpty && !volatile.isEmpty) ? Text(" ") : Text("")
            let volatilePart = Text(volatile)
                .font(.system(.body, design: .default))
                .foregroundColor(.secondary)
            (confirmedPart + separator + volatilePart)
                .lineSpacing(3)
                .opacity(isFinalizing ? 0.75 : 1.0)
        }
    }

    private func statusPill(
        icon: String,
        iconColor: Color,
        text: String,
        trailingHint: String,
        isWarning: Bool
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(iconColor)
            Text(text)
                .font(.system(.callout, design: .default))
                .foregroundStyle(.primary)
            Spacer(minLength: 12)
            Text(trailingHint)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .frame(maxWidth: 520)
        .background(hudBackground)
        .overlay(hudBorder(tint: isWarning ? .orange : nil))
        .shadow(color: .black.opacity(0.25), radius: 14, y: 5)
    }

    private func compactToast(icon: String, tint: Color, text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .font(.system(size: 14, weight: .semibold))
            Text(text)
                .font(.system(.callout, design: .default).weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(hudBackground)
        .overlay(hudBorder(tint: tint == .orange ? .orange : nil))
        .shadow(color: .black.opacity(0.24), radius: 12, y: 4)
    }

    private var hudBackground: some View {
        VisualEffectBlur(material: .hudWindow, blendingMode: .behindWindow)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func hudBorder(tint: Color?) -> some View {
        let baseOpacity: Double = contrast == .increased ? 0.65 : 0.22
        let strokeColor = tint?.opacity(0.55) ?? Color.primary.opacity(baseOpacity)
        return RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(strokeColor, lineWidth: contrast == .increased ? 1.5 : 1)
    }

    private func formatCountdown(_ seconds: Int) -> String {
        let mins = seconds / 60
        let secs = seconds % 60
        return String(format: "%d:%02d left", mins, secs)
    }
}

private struct AudioLevelDot: View {
    let level: Float
    let isFinalizing: Bool
    let reduceMotion: Bool

    var body: some View {
        let clamped = CGFloat(min(1.0, max(0.0, level)))
        let scale: CGFloat = reduceMotion ? 1.0 : (1.0 + clamped * 0.65)
        ZStack {
            Circle()
                .fill((isFinalizing ? Color.secondary : Color.red).opacity(0.24))
                .frame(width: 14, height: 14)
                .scaleEffect(scale)
            Circle()
                .fill(isFinalizing ? Color.secondary : Color.red)
                .frame(width: 8, height: 8)
        }
        .frame(width: 18, height: 18)
        .accessibilityHidden(true)
    }
}

private struct VisualEffectBlur: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = .active
    }
}
