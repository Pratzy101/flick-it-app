import AppKit
import FlickCore

/// The see-through desk: one `CardPanel` per received item, piled in arrival order.
/// AppModel owns it and calls `land`, `clear` and `setVisible`.
///
/// Removing cards: the × on a hovered card, Command- or Shift-click to select several and then
/// Delete or the floating pill, or the pill alone to clear everything. Removing only takes the
/// card off the desk; the file stays in the received folder.
@MainActor
final class DeskController {
    /// Called with the current card count after every land, remove and clear.
    var onChange: ((Int) -> Void)?
    private(set) var isVisible = true

    private var cards: [UUID: CardPanel] = [:]
    /// Card IDs from bottom to top of the pile.
    private var stack: [UUID] = []
    private var selected: Set<UUID> = []
    private lazy var controls = DeskControlsPanel { [weak self] in self?.removeSelectionOrClear() }

    init() {}

    func setVisible(_ visible: Bool) {
        guard visible != isVisible else { return }
        isVisible = visible
        if visible {
            for id in stack {
                cards[id]?.orderFrontRegardless()
            }
        } else {
            for panel in cards.values {
                panel.finishArrival()
                panel.orderOut(nil)
            }
        }
        updateControls()
    }

    /// A paired device can't bury the screen: past this, the oldest card leaves the desk
    /// (its file stays in the received folder).
    static let maxCards = 50

    func land(_ item: DeskItem) {
        guard cards[item.id] == nil else { return }
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        while stack.count >= Self.maxCards, let oldest = stack.first {
            remove(id: oldest)
        }

        let tilt = Double.random(in: -CardMetrics.maxRestingTilt...CardMetrics.maxRestingTilt)
        let panel = CardPanel(item: item, tilt: tilt)
        let id = item.id
        panel.onBringToFront = { [weak self] in self?.bringToFront(id) }
        panel.onRemoveRequest = { [weak self] in self?.remove(id: id) }
        panel.onSelectionToggle = { [weak self] in self?.toggleSelection(id) }
        panel.onPlainClick = { [weak self] in self?.clearSelection() }
        panel.onKeyCommand = { [weak self] in self?.handle($0) }
        cards[id] = panel
        stack.append(id)

        let center = landingCenter(for: item, panel: panel, on: screen)
        if isVisible {
            panel.arrive(
                atCardCenter: center,
                on: screen,
                velocity: item.velocity.sanitized(),
                reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            )
        } else {
            panel.place(atCardCenter: center)
        }
        onChange?(cards.count)
        updateControls()
    }

    func remove(id: UUID) {
        guard let panel = cards.removeValue(forKey: id) else { return }
        stack.removeAll { $0 == id }
        selected.remove(id)
        onChange?(cards.count)
        updateControls()
        panel.dismiss(animated: isVisible)
    }

    func clear() {
        let panels = Array(cards.values)
        cards.removeAll()
        stack.removeAll()
        selected.removeAll()
        onChange?(0)
        updateControls()
        for panel in panels {
            panel.dismiss(animated: isVisible)
        }
    }

    // MARK: Selection

    func toggleSelection(_ id: UUID) {
        guard let panel = cards[id] else { return }
        if selected.remove(id) == nil { selected.insert(id) }
        panel.state.isSelected = selected.contains(id)
        // A newly selected card takes the keyboard so Delete, Escape and Command-A work. Any card
        // holding it passes those to the desk, so it doesn't matter which one.
        if selected.contains(id) { panel.takeKeyboard() }
        updateControls()
    }

    func selectAll() {
        selected = Set(stack)
        for (id, panel) in cards { panel.state.isSelected = selected.contains(id) }
        updateControls()
    }

    func clearSelection() {
        guard !selected.isEmpty else { return }
        for id in selected { cards[id]?.state.isSelected = false }
        selected.removeAll()
        updateControls()
    }

    /// The pill: removes the selected cards, or every card when none are selected.
    func removeSelectionOrClear() {
        if selected.isEmpty {
            clear()
        } else {
            for id in stack where selected.contains(id) { remove(id: id) }
        }
    }

    private func handle(_ command: DeskKeyCommand) {
        switch command {
        case .removeSelection: if !selected.isEmpty { removeSelectionOrClear() }
        case .clearSelection: clearSelection()
        case .selectAll: selectAll()
        }
    }

    private func updateControls() {
        controls.update(cardCount: cards.count, selectedCount: selected.count, deskVisible: isVisible)
    }

    // MARK: Private

    private func bringToFront(_ id: UUID) {
        guard let panel = cards[id] else { return }
        if stack.last != id {
            stack.removeAll { $0 == id }
            stack.append(id)
        }
        if isVisible {
            panel.orderFrontRegardless()
        }
    }

    /// Maps the normalized landing point (origin top-left) onto the screen's visible frame,
    /// with a few points of jitter so a pile doesn't stack perfectly, then keeps the whole
    /// card inside the visible frame.
    private func landingCenter(for item: DeskItem, panel: CardPanel, on screen: NSScreen) -> NSPoint {
        let visible = screen.visibleFrame
        let landing = item.landing.clamped
        let target = NSPoint(
            x: visible.minX + CGFloat(landing.x) * visible.width + CGFloat.random(in: -8...8),
            y: visible.maxY - CGFloat(landing.y) * visible.height + CGFloat.random(in: -8...8)
        )
        return CardPanel.clamp(center: target, size: panel.clampSize, to: visible)
    }
}
