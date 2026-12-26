import AppKit
import SwiftUI

/// What the floating desk pill shows.
@MainActor
@Observable
final class DeskControlsState {
    var cardCount = 0
    var selectedCount = 0

    /// "Remove 3 Selected" while cards are selected, otherwise "Clear All 5".
    var title: String {
        selectedCount > 0 ? "Remove \(selectedCount) Selected" : "Clear All \(cardCount)"
    }

    var help: String {
        selectedCount > 0
            ? "Take the selected cards off the desk. Their files stay in the received folder. Escape deselects."
            : "Take every card off the desk. The files stay in the received folder."
    }
}

/// One × for many cards: a small floating pill at the top-right of the screen, shown while two or
/// more cards are out or any are selected. A borderless, non-activating panel like the cards, so
/// clicking it never takes focus from the app you are in.
final class DeskControlsPanel: NSPanel {
    let state = DeskControlsState()
    private let hosting: FirstMouseHostingView<DeskControlsView>
    private let onActivate: @MainActor () -> Void

    init(onActivate: @escaping @MainActor () -> Void) {
        self.onActivate = onActivate
        hosting = FirstMouseHostingView(rootView: DeskControlsView(state: state, onActivate: onActivate))
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 40),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isMovable = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        isExcludedFromWindowsMenu = true
        hosting.sizingOptions = []
        contentView = hosting
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("DeskControlsPanel is created in code only")
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// The pill's size for the current title. The panel's own hosting view has automatic sizing
    /// off (the panel sets its frame), and with sizing off it measures 0 × 0: the first version
    /// placed an invisible, zero-size pill. A throwaway view with default sizing measures it.
    func measuredSize() -> CGSize {
        let probe = NSHostingView(rootView: DeskControlsView(state: state, onActivate: onActivate))
        let size = probe.fittingSize
        guard size.width >= 40, size.height >= 20 else { return CGSize(width: 180, height: 40) }
        return CGSize(width: ceil(size.width), height: ceil(size.height))
    }

    /// Updates the counts, then shows the pill at the top-right of the main screen or hides it.
    func update(cardCount: Int, selectedCount: Int, deskVisible: Bool) {
        state.cardCount = cardCount
        state.selectedCount = selectedCount
        guard deskVisible, cardCount >= 2 || selectedCount > 0,
              let screen = NSScreen.main ?? NSScreen.screens.first else {
            orderOut(nil)
            return
        }
        let size = measuredSize()
        let visible = screen.visibleFrame
        setFrame(NSRect(x: visible.maxX - size.width - 16, y: visible.maxY - size.height - 12,
                        width: size.width, height: size.height), display: true)
        orderFrontRegardless()
    }
}

struct DeskControlsView: View {
    let state: DeskControlsState
    let onActivate: @MainActor () -> Void

    var body: some View {
        Button(action: onActivate) {
            Label(state.title, systemImage: "xmark.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .labelStyle(.titleAndIcon)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .padding(4)
        .fixedSize()
        .help(state.help)
        .accessibilityLabel(Text(verbatim: state.title))
        .accessibilityHint(Text(verbatim: state.help))
    }
}
