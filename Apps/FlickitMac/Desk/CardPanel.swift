import AppKit
import FlickCore
import SwiftUI
import UniformTypeIdentifiers

/// One card on the desk: a borderless, transparent, non-activating panel.
///
/// Empty desk space is not a window, so clicks there reach whatever is underneath. No global
/// event monitors and no Accessibility permission are involved.
final class CardPanel: NSPanel {
    let item: DeskItem
    let state: CardState
    /// The card's own size; the panel is larger by `margin` on every side.
    let cardSize: CGSize
    let margin: CGFloat
    /// Resting tilt in degrees, -6...6.
    let restingTilt: Double

    /// Called when the user clicks the card. The desk moves it to the top of the pile.
    var onBringToFront: (@MainActor () -> Void)?
    /// Called when the user chooses Remove from Desk or clicks the ×. The desk then calls `dismiss`.
    var onRemoveRequest: (@MainActor () -> Void)?
    /// Command- or Shift-click: add the card to the selection or take it out.
    var onSelectionToggle: (@MainActor () -> Void)?
    /// A plain click: the desk drops any selection, as Finder does.
    var onPlainClick: (@MainActor () -> Void)?
    /// Delete, Escape or Command-A while this card holds the keyboard (after a Command-click).
    var onKeyCommand: (@MainActor (DeskKeyCommand) -> Void)?

    private(set) var isDismissing = false
    private let animator = CardAnimator()
    private var thumbnailTask: Task<Void, Never>?

    init(item: DeskItem, tilt: Double) {
        let size = CardMetrics.size(for: item.kind)
        let margin = CardMetrics.margin(for: size)
        self.item = item
        self.state = CardState(tilt: tilt)
        self.cardSize = size
        self.margin = margin
        self.restingTilt = tilt
        let contentRect = NSRect(x: 0, y: 0, width: size.width + margin * 2, height: size.height + margin * 2)
        super.init(
            contentRect: contentRect,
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
        title = item.title

        let host = CardHostView(frame: NSRect(origin: .zero, size: contentRect.size))
        host.card = self
        let actions = CardActions(
            open: { [weak self] in self?.openItem() },
            reveal: { [weak self] in self?.revealItem() },
            copy: { [weak self] in self?.copyItem() },
            remove: { [weak self] in self?.onRemoveRequest?() }
        )
        let hosting = FirstMouseHostingView(rootView: CardView(item: item, state: state, actions: actions))
        hosting.sizingOptions = []
        hosting.frame = host.bounds
        hosting.autoresizingMask = [.width, .height]
        host.addSubview(hosting)
        contentView = host

        loadThumbnail()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("CardPanel is created in code only")
    }

    /// Key only when asked to (`becomesKeyOnlyIfNeeded`): the desk makes a card key after a
    /// selection click so Delete, Escape and Command-A reach it. Plain clicks never take the
    /// keyboard from the app you are in.
    override var canBecomeKey: Bool { true }

    /// Takes the keyboard for the selection shortcuts without activating Flick-it.
    func takeKeyboard() {
        makeKey()
        if let host = contentView { makeFirstResponder(host) }
    }
    override var canBecomeMain: Bool { false }

    /// Borderless windows may sit off screen; the fly-in starts below the bottom edge.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    // MARK: Geometry

    func origin(forCardCenter center: NSPoint) -> NSPoint {
        NSPoint(x: center.x - frame.width / 2, y: center.y - frame.height / 2)
    }

    /// Clamps a card centre so a card of `size` stays fully inside `rect`.
    static func clamp(center: NSPoint, size: CGSize, to rect: NSRect) -> NSPoint {
        let halfWidth = min(size.width / 2, rect.width / 2)
        let halfHeight = min(size.height / 2, rect.height / 2)
        return NSPoint(
            x: min(max(center.x, rect.minX + halfWidth), rect.maxX - halfWidth),
            y: min(max(center.y, rect.minY + halfHeight), rect.maxY - halfHeight)
        )
    }

    /// Card size plus a little room for the tilt, used when keeping a card on screen.
    var clampSize: CGSize {
        CGSize(width: cardSize.width + 16, height: cardSize.height + 16)
    }

    // MARK: Arrival

    /// Places the card without animating or showing it (used while the desk is hidden).
    func place(atCardCenter center: NSPoint) {
        animator.cancel()
        state.tilt = restingTilt
        state.scale = 1
        alphaValue = 1
        setFrameOrigin(origin(forCardCenter: center))
    }

    /// Shows the card and flies it in from below the screen along the flick, or fades it in
    /// at the landing spot when Reduce Motion is on.
    func arrive(atCardCenter center: NSPoint, on screen: NSScreen, velocity: Vector2, reduceMotion: Bool) {
        let end = origin(forCardCenter: center)

        if reduceMotion {
            state.tilt = restingTilt
            state.scale = 1
            setFrameOrigin(end)
            alphaValue = 0
            orderFrontRegardless()
            animator.run(
                [CardAnimator.Step(duration: 0.25, fromOrigin: end, toOrigin: end, fromAlpha: 0, toAlpha: 1, curve: .easeOut)],
                on: self,
                screen: screen
            ) { [weak self] in
                self?.invalidateShadow()
            }
            return
        }

        // Start fully below the bottom edge, offset sideways against the flick's dx so the
        // path traces the flick back to the phone.
        let slope = Self.slope(for: velocity)
        let startCenterY = screen.frame.minY - frame.height / 2
        let rise = center.y - startCenterY
        let startCenterX = min(max(center.x - CGFloat(slope) * rise, screen.frame.minX), screen.frame.maxX)
        let start = origin(forCardCenter: NSPoint(x: startCenterX, y: startCenterY))

        // Travel a few points past the spot, then ease back: the settle.
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = max(hypot(dx, dy), 1)
        let overshoot = NSPoint(x: end.x + dx / length * 6, y: end.y + dy / length * 6)

        // Lean into the flight, then spring back to the resting tilt on landing.
        let lean: Double = slope > 0.02 ? 5 : (slope < -0.02 ? -5 : (restingTilt >= 0 ? 4 : -4))
        state.tilt = restingTilt + lean
        state.scale = 1.04
        alphaValue = 1
        setFrameOrigin(start)
        orderFrontRegardless()

        animator.run(
            [
                CardAnimator.Step(
                    duration: Self.flightDuration(for: velocity),
                    fromOrigin: start,
                    toOrigin: overshoot,
                    curve: .easeOut,
                    onEnd: { [weak self] in self?.settle() }
                ),
                CardAnimator.Step(duration: 0.16, fromOrigin: overshoot, toOrigin: end, curve: .easeInOut),
            ],
            on: self,
            screen: screen
        )
    }

    private func settle() {
        withAnimation(.spring(duration: 0.4, bounce: 0.35)) {
            state.tilt = restingTilt
            state.scale = 1
        }
        // The window shadow follows the card's shape; refresh it once the spring has settled.
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            self?.invalidateShadow()
        }
    }

    /// Horizontal travel per point of rise, capped at ±0.6. A flick to the right (positive dx)
    /// gives a positive slope: the card starts left of its spot and travels right.
    static func slope(for velocity: Vector2) -> Double {
        let raw: Double
        if velocity.dy < -0.05 {
            raw = velocity.dx / -velocity.dy
        } else if velocity.dx == 0 {
            raw = 0
        } else {
            raw = velocity.dx > 0 ? 0.35 : -0.35
        }
        return min(0.6, max(-0.6, raw))
    }

    /// About 0.45 s for a typical flick, faster for harder ones.
    static func flightDuration(for velocity: Vector2) -> CFTimeInterval {
        min(0.5, max(0.28, 0.55 - 0.04 * velocity.length))
    }

    // MARK: Interaction

    /// Called on mouse-down: stops a landing in progress so the card can be grabbed mid-flight.
    func interruptArrival() {
        guard animator.isRunning, !isDismissing else { return }
        animator.cancel()
        alphaValue = 1
        state.tilt = restingTilt
        state.scale = 1
        invalidateShadow()
    }

    /// Jumps any landing to its end (used when the desk hides mid-flight).
    func finishArrival() {
        guard !isDismissing else { return }
        animator.finish()
    }

    func bringToFront() {
        onBringToFront?()
    }

    /// Moves the card with the mouse, keeping it inside the visible frame of the screen under
    /// the pointer.
    func moveCard(toOrigin proposed: NSPoint, mouse: NSPoint) {
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? self.screen ?? NSScreen.main
        guard let visible = screen?.visibleFrame else {
            setFrameOrigin(proposed)
            return
        }
        let center = NSPoint(x: proposed.x + frame.width / 2, y: proposed.y + frame.height / 2)
        setFrameOrigin(origin(forCardCenter: Self.clamp(center: center, size: clampSize, to: visible)))
    }

    // MARK: Commands

    func openItem() {
        if let url = item.fileURL {
            // Anything that runs code when opened is revealed in Finder instead, so a double-click
            // on a received card never launches a script, installer or app.
            if Self.runsCodeWhenOpened(url) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
                return
            }
            if !NSWorkspace.shared.open(url) { NSSound.beep() }
        } else if let link = item.link, AppModel.isWebLink(link) {
            // Second scheme check: only http and https ever reach NSWorkspace.
            NSWorkspace.shared.open(link)
        } else {
            NSSound.beep()
        }
    }

    private static let codeExtensions: Set<String> = [
        "app", "command", "terminal", "tool", "sh", "zsh", "bash", "csh", "py", "rb", "pl", "js",
        "scpt", "applescript", "scptd", "workflow", "action", "pkg", "mpkg", "jar", "fileloc",
        "webloc", "inetloc", "dmg", "prefpane", "saver", "kext", "plugin", "osax", "shortcut",
    ]

    static func runsCodeWhenOpened(_ url: URL) -> Bool {
        if codeExtensions.contains(url.pathExtension.lowercased()) { return true }
        if FileManager.default.isExecutableFile(atPath: url.path) { return true }
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .executable) || type.conforms(to: .script)
            || type.conforms(to: .application) || type.conforms(to: .package)
    }

    func revealItem() {
        guard let url = item.fileURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func copyItem() {
        let pasteboard = NSPasteboard.general
        // Text cards copy the text itself, which is what you want to paste.
        if item.kind == .text, let url = item.fileURL, let text = try? String(contentsOf: url, encoding: .utf8) {
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        } else if let url = item.fileURL {
            pasteboard.clearContents()
            pasteboard.writeObjects([url as NSURL])
        } else if let link = item.link, AppModel.isWebLink(link) {
            let entry = NSPasteboardItem()
            entry.setString(link.absoluteString, forType: .URL)
            entry.setString(link.absoluteString, forType: .string)
            pasteboard.clearContents()
            pasteboard.writeObjects([entry])
        }
    }

    /// What a drag-out carries: the file, or the web link.
    func pasteboardWriter() -> (any NSPasteboardWriting)? {
        if let url = item.fileURL { return url as NSURL }
        if let link = item.link, AppModel.isWebLink(link) { return link as NSURL }
        return nil
    }

    /// Image shown under the pointer during a drag-out.
    func dragImage() -> NSImage {
        if let thumbnail = state.thumbnail { return thumbnail }
        if let url = item.fileURL { return Thumbnailer.icon(for: url) }
        return NSImage(systemSymbolName: "link", accessibilityDescription: nil) ?? NSImage()
    }

    // MARK: Exit

    /// Animates the card out and closes the panel. Safe to call more than once.
    func dismiss(animated: Bool) {
        guard !isDismissing else { return }
        isDismissing = true
        thumbnailTask?.cancel()
        animator.cancel()
        onBringToFront = nil
        onRemoveRequest = nil
        onSelectionToggle = nil
        onPlainClick = nil
        onKeyCommand = nil
        guard animated, isVisible else {
            orderOut(nil)
            close()
            return
        }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !reduceMotion {
            withAnimation(.easeIn(duration: 0.18)) {
                state.scale = 0.85
            }
        }
        let here = frame.origin
        animator.run(
            [CardAnimator.Step(
                duration: reduceMotion ? 0.2 : 0.18,
                fromOrigin: here,
                toOrigin: here,
                fromAlpha: alphaValue,
                toAlpha: 0,
                curve: .easeIn
            )],
            on: self,
            screen: screen ?? NSScreen.main
        ) { [weak self] in
            self?.orderOut(nil)
            self?.close()
        }
    }

    // MARK: Thumbnail

    private func loadThumbnail() {
        guard item.fileURL != nil else { return }
        let item = self.item
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let size = CGSize(width: CardMetrics.width, height: CardMetrics.mediaHeight)
        thumbnailTask = Task { [weak self] in
            let image = await Thumbnailer.preview(for: item, size: size, scale: scale)
            guard !Task.isCancelled, let self else { return }
            self.state.thumbnail = image
            self.invalidateShadow()
        }
    }
}

// MARK: - Mouse handling

/// The panel's content view. It owns all mouse handling so the SwiftUI card stays a pure
/// drawing: drag moves the panel, Option-drag or the grip drags a copy out, double-click
/// opens, right-click shows the menu.
final class CardHostView: NSView {
    weak var card: CardPanel?

    private enum DragMode {
        case none
        case pendingMove
        case moving
        case pendingExport
        case exporting
    }

    private var dragMode: DragMode = .none
    private var mouseDownScreenPoint: NSPoint = .zero
    private var originAtMouseDown: NSPoint = .zero
    private var hoverArea: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }

    // MARK: Hover

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { updateHover(event) }
    override func mouseMoved(with event: NSEvent) { updateHover(event) }

    override func mouseExited(with event: NSEvent) {
        card?.state.isHovered = false
    }

    /// The × shows only while the pointer is over the card itself, not its transparent margin.
    private func updateHover(_ event: NSEvent) {
        guard let card, !card.isDismissing else { return }
        let local = convert(event.locationInWindow, from: nil)
        let inside = cardPoint(for: local).map { CGRect(origin: .zero, size: card.cardSize).contains($0) } ?? false
        if card.state.isHovered != inside { card.state.isHovered = inside }
    }

    private func isOnClose(_ point: NSPoint) -> Bool {
        guard let card, let cardPoint = cardPoint(for: point) else { return false }
        return CardMetrics.closeHitRect(in: card.cardSize).contains(cardPoint)
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        guard let card, let command = DeskKeyCommand(event) else {
            super.keyDown(with: event)
            return
        }
        card.onKeyCommand?(command)
    }

    /// Only the card itself takes clicks; the transparent margin around the tilted card
    /// returns nil.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview.map { convert(point, from: $0) } ?? point
        guard bounds.contains(local), let cardPoint = cardPoint(for: local), let card else { return nil }
        let cardBounds = CGRect(origin: .zero, size: card.cardSize)
        return cardBounds.contains(cardPoint) ? self : nil
    }

    /// Maps a point in this view to the unrotated, unscaled card (origin top-left, y down).
    private func cardPoint(for point: NSPoint) -> CGPoint? {
        guard let card else { return nil }
        let dx = point.x - bounds.midX
        let dy = point.y - bounds.midY
        let angle = CGFloat(card.state.tilt) * .pi / 180
        let scale = max(card.state.scale, 0.01)
        let x = (dx * cos(angle) + dy * sin(angle)) / scale
        let y = (-dx * sin(angle) + dy * cos(angle)) / scale
        return CGPoint(x: x + card.cardSize.width / 2, y: y + card.cardSize.height / 2)
    }

    private func isInGrip(_ point: NSPoint) -> Bool {
        guard let card, let cardPoint = cardPoint(for: point) else { return false }
        return CardMetrics.gripHitRect(in: card.cardSize).contains(cardPoint)
    }

    override func mouseDown(with event: NSEvent) {
        guard let card, !card.isDismissing else { return }
        if event.modifierFlags.contains(.control) {
            if let menu = menu(for: event) {
                NSMenu.popUpContextMenu(menu, with: event, for: self)
            }
            return
        }
        card.interruptArrival()
        let local = convert(event.locationInWindow, from: nil)

        // Command- or Shift-click selects; nothing moves.
        if !event.modifierFlags.intersection([.command, .shift]).isEmpty {
            dragMode = .none
            card.onSelectionToggle?()
            return
        }
        // The hover × removes the card.
        if isOnClose(local) {
            dragMode = .none
            card.onRemoveRequest?()
            return
        }
        card.onPlainClick?()
        card.bringToFront()

        if event.clickCount == 2 {
            dragMode = .none
            card.openItem()
            return
        }

        mouseDownScreenPoint = NSEvent.mouseLocation
        originAtMouseDown = card.frame.origin
        let wantsExport = event.modifierFlags.contains(.option) || isInGrip(local)
        dragMode = wantsExport ? .pendingExport : .pendingMove
    }

    override func mouseDragged(with event: NSEvent) {
        guard let card, !card.isDismissing else { return }
        let now = NSEvent.mouseLocation
        let dx = now.x - mouseDownScreenPoint.x
        let dy = now.y - mouseDownScreenPoint.y
        let distance = hypot(dx, dy)

        switch dragMode {
        case .pendingExport:
            if distance > 3 {
                dragMode = .exporting
                beginExport(with: event)
            }
        case .pendingMove:
            if distance > 2 {
                dragMode = .moving
                card.moveCard(toOrigin: NSPoint(x: originAtMouseDown.x + dx, y: originAtMouseDown.y + dy), mouse: now)
            }
        case .moving:
            card.moveCard(toOrigin: NSPoint(x: originAtMouseDown.x + dx, y: originAtMouseDown.y + dy), mouse: now)
        case .none, .exporting:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        if dragMode != .exporting { dragMode = .none }
    }

    // MARK: Context menu

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let card, !card.isDismissing else { return nil }
        card.interruptArrival()
        card.bringToFront()
        let menu = NSMenu()
        addItem(to: menu, title: "Open", action: #selector(openFromMenu))
        if card.item.fileURL != nil {
            addItem(to: menu, title: "Reveal in Finder", action: #selector(revealFromMenu))
        }
        addItem(to: menu, title: card.item.kind == .link ? "Copy Link" : "Copy", action: #selector(copyFromMenu))
        menu.addItem(.separator())
        addItem(to: menu, title: card.state.isSelected ? "Deselect" : "Select", action: #selector(selectFromMenu))
        addItem(to: menu, title: "Remove from Desk", action: #selector(removeFromMenu))
        return menu
    }

    private func addItem(to menu: NSMenu, title: String, action: Selector) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
    }

    @objc private func openFromMenu() { card?.openItem() }
    @objc private func revealFromMenu() { card?.revealItem() }
    @objc private func copyFromMenu() { card?.copyItem() }
    @objc private func removeFromMenu() { card?.onRemoveRequest?() }
    @objc private func selectFromMenu() { card?.onSelectionToggle?() }

    // MARK: Drag out

    private func beginExport(with event: NSEvent) {
        guard let card, let writer = card.pasteboardWriter() else {
            dragMode = .none
            return
        }
        let image = card.dragImage()
        let side: CGFloat = 72
        let aspect = image.size.height > 0 ? image.size.width / image.size.height : 1
        let size = aspect >= 1
            ? CGSize(width: side, height: side / aspect)
            : CGSize(width: side * aspect, height: side)
        let point = convert(event.locationInWindow, from: nil)
        let draggingItem = NSDraggingItem(pasteboardWriter: writer)
        draggingItem.setDraggingFrame(
            NSRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height),
            contents: image
        )
        let session = beginDraggingSession(with: [draggingItem], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
    }
}

extension CardHostView: NSDraggingSource {
    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool {
        true
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        dragMode = .none
    }
}

/// Keyboard shortcuts on the desk while a selected card holds the keyboard.
enum DeskKeyCommand {
    /// Delete or Forward Delete: remove the selected cards.
    case removeSelection
    /// Escape: drop the selection.
    case clearSelection
    /// Command-A: select every card.
    case selectAll

    init?(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case 51, 117: self = .removeSelection
        case 53: self = .clearSelection
        default:
            guard flags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "a" else { return nil }
            self = .selectAll
        }
    }
}
