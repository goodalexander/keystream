import AppKit
import KeyStreamCore
import SwiftUI

/// Non-activating, click-through floating NSPanel anchored near the bottom center
/// of the active display above the Dock. Never steals focus or changes frontmostApplication.
@MainActor
public final class CaptionPanelController {
    private final class NonActivatingPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private let viewModel: CaptionHUDViewModel
    private let panel: NonActivatingPanel
    private let hostingView: NSHostingView<CaptionBarView>

    public init() {
        self.viewModel = CaptionHUDViewModel()
        let rootView = CaptionBarView(viewModel: viewModel)
        self.hostingView = NSHostingView(rootView: rootView)

        let panel = NonActivatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 64),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .ignoresCycle,
            .stationary
        ]
        panel.ignoresMouseEvents = true
        panel.contentView = hostingView
        self.panel = panel
    }

    public func update(_ state: HUDState) {
        viewModel.state = state
        if state == .hidden {
            panel.orderOut(nil)
            return
        }

        repositionAndResize()
        // Never use makeKeyAndOrderFront or NSApp.activate — preserve user focus strictly.
        panel.orderFrontRegardless()
    }

    private func repositionAndResize() {
        let screen = targetScreen()
        let visible = screen.visibleFrame
        let maxWidth = min(
            KeyStreamConstants.maxHUDWidthPoints,
            max(280, visible.width - (KeyStreamConstants.hudHorizontalMarginPoints * 2))
        )

        hostingView.setFrameSize(NSSize(width: maxWidth, height: 120))
        let fitting = hostingView.fittingSize
        let width = min(maxWidth, max(220, ceil(fitting.width) + 4))
        let height = min(110, max(44, ceil(fitting.height) + 4))

        let originX = visible.midX - (width / 2.0)
        let originY = visible.minY + KeyStreamConstants.hudBottomInsetPoints

        panel.setFrame(
            NSRect(x: round(originX), y: round(originY), width: width, height: height),
            display: true
        )
    }

    private func targetScreen() -> NSScreen {
        // Prefer screen containing mouse cursor (reliable across full-screen Spaces without Accessibility).
        let mouseLocation = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) {
            return screen
        }
        return NSScreen.main ?? NSScreen.screens[0]
    }
}
