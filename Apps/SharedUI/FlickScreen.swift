import FlickCore
import SwiftUI
import UIKit

/// How the flick screen shows an item: a thumbnail when there is one, otherwise the kind's symbol.
/// `@unchecked Sendable` because of `UIImage`, which is immutable and safe to share across threads.
struct FlickPreview: @unchecked Sendable {
    var thumbnail: UIImage?
    var title: String
    var subtitle: String
    var kind: ItemKind
    /// How many items one flick sends. The card shows a stack and a badge when more than one.
    var count: Int

    init(thumbnail: UIImage? = nil, title: String, subtitle: String, kind: ItemKind, count: Int = 1) {
        self.thumbnail = thumbnail
        self.title = title
        self.subtitle = subtitle
        self.kind = kind
        self.count = count
    }

    /// One card for a whole batch: the first item's look, with a count and a combined subtitle.
    static func batch(_ previews: [FlickPreview]) -> FlickPreview {
        guard var first = previews.first else {
            return FlickPreview(title: "Nothing to send", subtitle: "", kind: .document)
        }
        guard previews.count > 1 else { return first }
        let kinds = Set(previews.map(\.kind))
        first.title = "\(previews.count) items"
        first.subtitle = kinds.count == 1 ? "\(previews.count) \(first.kind.displayName.lowercased())s" : "Photos, files and more"
        first.count = previews.count
        return first
    }
}

extension ItemKind {
    var symbolName: String {
        switch self {
        case .photo: "photo"
        case .video: "film"
        case .document: "doc.fill"
        case .link: "link"
        case .text: "text.alignleft"
        }
    }

    var displayName: String {
        switch self {
        case .photo: "Photo"
        case .video: "Video"
        case .document: "Document"
        case .link: "Link"
        case .text: "Text"
        }
    }
}

/// The content card. Drag it; flick it up to send it to the selected Mac.
/// Shared with the Share Extension (`doneTitle` lets the extension say "Done").
struct FlickScreen: View {
    let model: SenderModel
    let items: [OutgoingItem]
    let preview: FlickPreview
    let doneTitle: String
    let onDone: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.doctorPresenter) private var doctorPresenter
    @State private var aimer = MotionAimer()
    @State private var dragOffset: CGSize = .zero
    @State private var cardScale: CGFloat = 1
    @State private var cardOpacity: Double = 1
    /// True from the flick until the card comes back after a failure.
    @State private var isAway = false
    @State private var lastRequest: SendRequest?
    @State private var screenHeight: CGFloat = 844
    /// Armed while a finger is on the card (hold-and-flick).
    @State private var isTouchArmed = false
    /// Hands-free: armed until this moment without touching the phone. Set when the screen opens
    /// and each time a finger leaves the card (D33).
    @State private var handsFreeUntil: Date?
    @State private var detector = FlickGestureDetector()

    /// How long the wrist flick stays armed hands-free after the screen opens or the card is tapped.
    static let handsFreeWindow: TimeInterval = 30

    init(
        model: SenderModel,
        item: OutgoingItem,
        preview: FlickPreview,
        doneTitle: String = "Flick Another",
        onDone: @escaping () -> Void
    ) {
        self.init(model: model, items: [item], preview: preview, doneTitle: doneTitle, onDone: onDone)
    }

    /// Several items sent by one flick (a multi-selection from the share sheet).
    init(
        model: SenderModel,
        items: [OutgoingItem],
        preview: FlickPreview,
        doneTitle: String = "Flick Another",
        onDone: @escaping () -> Void
    ) {
        self.model = model
        self.items = items
        self.preview = preview
        self.doneTitle = doneTitle
        self.onDone = onDone
    }

    var body: some View {
        VStack(spacing: 16) {
            AimPreview(aimer: aimer, model: model)
                .frame(minHeight: 96)
            Spacer(minLength: 0)
            cardArea
                .zIndex(1)
            Spacer(minLength: 0)
            statusArea
                .frame(maxWidth: .infinity)
                .frame(minHeight: 140, alignment: .top)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { updateScreenHeight(proxy) }
                    .onChange(of: proxy.size) { _, _ in updateScreenHeight(proxy) }
            }
        }
        .navigationTitle(macName)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(model.isBusy)
        .onAppear(perform: appear)
        .onDisappear {
            handsFreeUntil = nil
            aimer.stop()
        }
        .onChange(of: model.transfer) { _, state in transferChanged(to: state) }
        // Another computer picked after a result: the card comes back, ready to flick to it.
        .onChange(of: model.selectedMacID) { _, _ in
            if !model.isBusy { bringBack() }
        }
        // Leaving the screen (another app, the lock button) disarms; coming back re-arms.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { armHandsFree() } else { handsFreeUntil = nil }
        }
        .task(id: handsFreeUntil) {
            guard let until = handsFreeUntil else { return }
            let wait = until.timeIntervalSinceNow
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            if !Task.isCancelled, handsFreeUntil == until { handsFreeUntil = nil }
        }
    }

    // MARK: Card

    private var cardArea: some View {
        ZStack {
            CardFace(preview: preview)
                .frame(width: 250, height: 310)
                .scaleEffect(cardScale)
                .rotationEffect(.degrees(Double(dragOffset.width) / 20))
                .offset(dragOffset)
                .opacity(cardOpacity)
                .gesture(dragGesture, including: canDrag ? .all : .subviews)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("\(preview.kind.displayName): \(preview.title)"))
                .accessibilityHint(Text(cardHint))
                .accessibilityAction(named: Text("Send to \(macName)")) { sendToCentre() }
                .accessibilityHidden(isAway)

            if isLanded {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 96, weight: .semibold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .green)
                    .transition(reduceMotion ? AnyTransition.opacity : AnyTransition.scale.combined(with: .opacity))
                    .accessibilityLabel(Text("Landed"))
            }
        }
        .animation(landAnimation, value: isLanded)
    }

    private var landAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.45, dampingFraction: 0.65)
    }

    private var dragGesture: some Gesture {
        // Global space: the card itself moves and rotates, so its local space would feed back.
        // Distance 0 so a finger resting on the card arms the wrist flick at once.
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                if !isTouchArmed, !isAway { armTouch() }
                if dragOffset == .zero { Haptics.prepareImpact() }
                dragOffset = value.translation
            }
            .onEnded { value in
                isTouchArmed = false
                release(translation: value.translation, velocity: value.velocity)
                // Still here (a tap, or a swipe too slow to send): another 30 s hands-free.
                if !isAway { armHandsFree(feedback: true) }
            }
    }

    private func release(translation: CGSize, velocity: CGSize) {
        // A wrist flick already sent it while the finger was still down.
        guard !isAway else { return }
        let swipe = Vector2(dx: Double(velocity.width), dy: Double(velocity.height))
        guard AimSolver.isFlick(velocity: swipe) else {
            springBack()
            return
        }
        guard model.canSend else {
            Haptics.notify(.warning)
            springBack()
            return
        }
        let landing = AimSolver.solve(model.aimInput(attitude: aimer.currentAttitude, swipeVelocity: swipe))
        // The protocol carries velocity in screen heights per second.
        let height = max(Double(screenHeight), 1)
        let request = SendRequest(landing: landing, velocity: Vector2(dx: swipe.dx / height, dy: swipe.dy / height))
        Haptics.impact(.medium)
        flyAway(from: translation, velocity: velocity)
        send(request)
    }

    private func armTouch() {
        isTouchArmed = true
        detector.reset()
    }

    /// Arms the wrist flick for `handsFreeWindow` without touching the phone.
    private func armHandsFree(feedback: Bool = false) {
        // No scene-phase check here: the Share Extension may not report one. Leaving the screen
        // still disarms through the phase change.
        guard model.motionFlickEnabled, aimer.isAvailable, canDrag else { return }
        if handsFreeUntil == nil { detector.reset() }
        handsFreeUntil = Date().addingTimeInterval(Self.handsFreeWindow)
        if feedback { Haptics.selection() }
    }

    private var isHandsFreeArmed: Bool {
        guard let handsFreeUntil else { return false }
        return handsFreeUntil > Date()
    }

    /// Every motion sample while armed (finger on the card, or hands-free) goes to the detector.
    private func handleMotion(_ reading: MotionReading) {
        guard isTouchArmed || isHandsFreeArmed, model.motionFlickEnabled, canDrag else { return }
        guard let flick = detector.add(reading) else { return }
        // Nothing can go: say so and stay armed for when the Mac is back.
        guard model.canSend else {
            Haptics.notify(.warning)
            return
        }
        isTouchArmed = false
        handsFreeUntil = nil
        motionFlick(flick)
    }

    /// A recognised wrist flick: aim from where the phone pointed just before it, then send.
    private func motionFlick(_ flick: FlickGestureDetector.Flick) {
        guard model.canSend else {
            Haptics.notify(.warning)
            return
        }
        let landing: NormalizedPoint
        if let aim = flick.aim, model.calibration != nil {
            var input = model.aimInput(attitude: aim, swipeVelocity: Vector2(dx: 0, dy: -1))
            input.tiltWeight = 1
            landing = AimSolver.solve(input)
        } else {
            // Without calibration there is no "centre" to aim from.
            landing = .center
        }
        Haptics.impact(.heavy)
        flyAway(from: dragOffset, velocity: CGSize(width: 0, height: -1800 - 1400 * flick.strength))
        send(SendRequest(landing: landing, velocity: Vector2(dx: 0, dy: -(1.5 + 3.5 * flick.strength))))
    }

    /// Accessibility action: sends to the centre of the screen without a gesture.
    private func sendToCentre() {
        guard canDrag, model.canSend else {
            let reason = model.canSend ? "Already sending." : "\(macName) isn't on the network."
            UIAccessibility.post(notification: .announcement, argument: reason)
            return
        }
        flyAway(from: dragOffset, velocity: CGSize(width: 0, height: -1800))
        send(SendRequest(landing: .center, velocity: Vector2(dx: 0, dy: -2)))
    }

    private func retry() {
        guard let request = lastRequest, !model.isBusy else { return }
        guard model.canSend else {
            Haptics.notify(.warning)
            return
        }
        Haptics.impact(.medium)
        flyAway(from: dragOffset, velocity: CGSize(width: 0, height: -1800))
        send(request)
    }

    private func send(_ request: SendRequest) {
        lastRequest = request
        let model = self.model
        let items = self.items
        Task {
            await model.send(items, landing: request.landing, velocity: request.velocity)
        }
    }

    // MARK: Card animation

    /// Continues the card along the release velocity until it clears the top edge.
    /// With Reduce Motion on, it fades in place instead.
    private func flyAway(from start: CGSize, velocity: CGSize) {
        isAway = true
        guard !reduceMotion else {
            withAnimation(.easeOut(duration: 0.25)) { cardOpacity = 0 }
            return
        }
        let speed = max(hypot(velocity.width, velocity.height), 1)
        let directionX = velocity.width / speed
        let directionY = min(velocity.height / speed, -0.2)
        let travel = max(screenHeight + start.height, 1) / -directionY
        let target = CGSize(width: start.width + directionX * travel, height: start.height + directionY * travel)
        // An ease-out starts at twice its average speed, so this matches the finger's speed.
        let duration = min(max(2 * travel / speed, 0.18), 0.5)
        withAnimation(.easeOut(duration: duration)) {
            dragOffset = target
            cardScale = 0.6
        }
    }

    private func springBack() {
        let animation: Animation = reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.35, dampingFraction: 0.7)
        withAnimation(animation) { dragOffset = .zero }
    }

    private func bringBack() {
        guard isAway else { return }
        isAway = false
        defer { armHandsFree() }
        if reduceMotion {
            dragOffset = .zero
            cardScale = 1
            withAnimation(.easeInOut(duration: 0.25)) { cardOpacity = 1 }
        } else {
            withAnimation(.spring(response: 0.5, dampingFraction: 0.78)) {
                dragOffset = .zero
                cardScale = 1
                cardOpacity = 1
            }
        }
    }

    // MARK: Status

    @ViewBuilder
    private var statusArea: some View {
        switch model.transfer {
        case .idle:
            if isAway {
                ProgressRow(title: "Preparing…", detail: nil, fraction: nil)
            } else {
                idleHint
            }
        case .active(let progress):
            VStack(spacing: 10) {
                ProgressRow(title: Self.phaseText(progress), detail: Self.detailText(progress), fraction: Self.ringFraction(progress))
                Button("Cancel", role: .cancel) {
                    model.cancelTransfer()
                }
                .font(.subheadline)
                .accessibilityHint("Stops sending. Sending again resumes where it stopped.")
            }
        case .landed(let name):
            VStack(spacing: 12) {
                VStack(spacing: 2) {
                    Text("Landed on \(resultName)")
                        .font(.headline)
                    Text(name)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let report = model.lastReport {
                        Text(Self.reportText(report))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                .accessibilityElement(children: .combine)
                Button {
                    model.resetTransfer()
                    onDone()
                } label: {
                    Text(doneTitle).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        case .failed(let message):
            VStack(spacing: 12) {
                Label {
                    Text(message)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
                failureHelp
                Button(action: retry) {
                    Text("Retry").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(lastRequest == nil || !model.canSend)
                Text("Or flick the card again.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The connection doctor in the app; in the share sheet, a pointer to the app.
    @ViewBuilder
    private var failureHelp: some View {
        if let diagnosis = model.diagnosis, diagnosis != .other {
            if model.context == .shareExtension {
                Text("Open Flick-it to see why.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if let doctorPresenter {
                doctorPresenter.make(model)
            }
        }
    }

    @ViewBuilder
    private var idleHint: some View {
        VStack(spacing: 6) {
            if model.canSend {
                Label("Flick the card up toward \(macName)", systemImage: "arrow.up")
                    .font(.headline)
                Text(hintDetail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if model.motionFlickEnabled, aimer.isReceivingData {
                    wristStatus
                }
            } else {
                Label("\(macName) isn't on the network", systemImage: "wifi.exclamationmark")
                    .font(.headline)
                    .foregroundStyle(.orange)
                Text("Open Flick-it on your Mac and keep both devices on the same Wi-Fi.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .combine)
    }

    /// "Wrist flick armed · 24 s", or how to arm it again once the time is up.
    private var wristStatus: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = handsFreeUntil.map { Int($0.timeIntervalSince(context.date).rounded(.up)) } ?? 0
            Group {
                if remaining > 0 {
                    Label("Wrist flick armed · \(remaining) s", systemImage: "dot.radiowaves.up.forward")
                        .foregroundStyle(.green)
                } else {
                    Label("Tap the card to arm the wrist flick", systemImage: "hand.tap")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.footnote.weight(.medium))
            .monospacedDigit()
        }
        .padding(.top, 2)
    }

    // MARK: Lifecycle

    private func appear() {
        DebugLog.write("ui", "flick screen: \(items.count) item(s)")
        if !model.isBusy { model.resetTransfer() }
        aimer.yawAnchor = model.calibration?.reference.yaw ?? 0
        aimer.onReading = { reading in handleMotion(reading) }
        aimer.start()
        armHandsFree()
    }

    private func transferChanged(to state: SenderModel.TransferState) {
        // Only react to sends this screen started.
        guard isAway else { return }
        switch state {
        case .landed:
            Haptics.notify(.success)
            UIAccessibility.post(notification: .announcement, argument: "Landed on \(resultName)")
        case .failed(let message):
            Haptics.notify(.error)
            UIAccessibility.post(notification: .announcement, argument: message)
            bringBack()
        case .idle, .active:
            break
        }
    }

    private func updateScreenHeight(_ proxy: GeometryProxy) {
        let height = proxy.size.height + proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom
        if height > 0 { screenHeight = height }
    }

    // MARK: Derived state

    private var macName: String { model.selectedMac?.name ?? "your Mac" }

    /// Where the last send actually went.
    private var resultName: String { model.lastTargetName ?? macName }

    private var canDrag: Bool { !model.isBusy && !isAway }

    private var aimsWithTilt: Bool { model.calibration != nil && aimer.isReceivingData }

    private var hintDetail: String {
        let wrist = model.motionFlickEnabled && aimer.isReceivingData
        switch (wrist, aimsWithTilt) {
        case (true, true): return "Or flick your wrist toward the Mac, no need to touch the card. Point where it should land."
        case (true, false): return "Or flick your wrist toward the Mac, no need to touch the card."
        case (false, true): return "Point your iPhone where it should land."
        case (false, false): return "The angle and speed of your swipe aim it."
        }
    }

    private var isLanded: Bool {
        if case .landed = model.transfer { return true }
        return false
    }

    private var cardHint: String {
        guard model.canSend else { return "\(macName) isn't on the network." }
        return canDrag ? "Flick up to send to \(macName)." : ""
    }

    /// "Direct link · 3.2 MB in 1.2 s", so a slow route shows up right away.
    static func reportText(_ report: SendReport) -> String {
        let route = report.route == .direct ? "Direct link" : "Wi-Fi"
        let size = ByteCountFormatter.string(fromByteCount: report.bytes, countStyle: .file)
        let time = report.seconds < 10 ? String(format: "%.1f s", report.seconds) : "\(Int(report.seconds.rounded())) s"
        let retry = report.attempts > 1 ? " · reconnected once" : ""
        return "\(route) · \(size) in \(time)\(retry)"
    }

    private static func phaseText(_ progress: TransferProgress) -> String {
        switch progress.phase {
        case .preparing: "Preparing…"
        case .connecting: "Connecting…"
        case .waitingForMac: "Waiting for Mac…"
        case .sending:
            progress.itemCount > 1
                ? "Sending \(progress.itemIndex + 1) of \(progress.itemCount) · \(Int((progress.fraction * 100).rounded(.down)))%"
                : "Sending \(Int((progress.fraction * 100).rounded(.down)))%"
        case .verifying: "Verifying…"
        case .landed: "Landed"
        }
    }

    private static func detailText(_ progress: TransferProgress) -> String? {
        guard progress.phase == .sending, progress.totalBytes > 0 else { return nil }
        let sent = progress.sentBytes.formatted(.byteCount(style: .file))
        let total = progress.totalBytes.formatted(.byteCount(style: .file))
        return "\(sent) of \(total)"
    }

    /// Nil shows a spinner (no byte counts yet).
    private static func ringFraction(_ progress: TransferProgress) -> Double? {
        switch progress.phase {
        case .preparing, .connecting, .waitingForMac: nil
        case .sending: progress.fraction
        case .verifying, .landed: 1
        }
    }
}

/// What was sent last, kept for Retry.
private struct SendRequest: Equatable, Sendable {
    let landing: NormalizedPoint
    let velocity: Vector2
}

// MARK: - Pieces

private struct CardFace: View {
    let preview: FlickPreview

    var body: some View {
        VStack(spacing: 0) {
            Color(uiColor: .tertiarySystemFill)
                .overlay { artwork }
                .clipped()
            VStack(alignment: .leading, spacing: 2) {
                Text(preview.title)
                    .font(.headline)
                    .lineLimit(1)
                Text(preview.subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(Color(uiColor: .secondarySystemBackground))
        }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        }
        .overlay(alignment: .topTrailing) {
            if preview.count > 1 {
                Text(verbatim: "\(preview.count)")
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.accentColor, in: Capsule())
                    .padding(12)
                    .accessibilityLabel(Text("\(preview.count) items"))
            }
        }
        .background {
            // A hint of the stack behind the top card.
            if preview.count > 1 {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemBackground))
                    .rotationEffect(.degrees(4))
                    .offset(x: 6, y: 4)
                    .shadow(color: .black.opacity(0.12), radius: 10, y: 6)
            }
        }
        .shadow(color: .black.opacity(0.18), radius: 18, y: 10)
    }

    @ViewBuilder
    private var artwork: some View {
        if let thumbnail = preview.thumbnail {
            Image(uiImage: thumbnail)
                .resizable()
                .scaledToFill()
                .overlay {
                    if preview.kind == .video {
                        Image(systemName: "play.circle.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(.white)
                            .shadow(radius: 4)
                    }
                }
        } else {
            ZStack {
                LinearGradient(
                    colors: [Color.accentColor.opacity(0.9), Color.accentColor.opacity(0.55)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Image(systemName: preview.kind.symbolName)
                    .font(.system(size: 64, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
    }
}

/// Live aim preview: a small "Mac screen" with a dot where the item would land right now.
/// Its own view so the 60 Hz attitude updates redraw only this.
private struct AimPreview: View {
    let aimer: MotionAimer
    let model: SenderModel

    var body: some View {
        if let attitude = aimer.currentAttitude, let calibration = model.calibration {
            let input = model.aimInput(attitude: attitude, swipeVelocity: .zero)
            let point = AimSolver.tiltPoint(attitude: attitude, calibration: calibration, gainX: input.gainX, gainY: input.gainY)
            VStack(spacing: 6) {
                Button {
                    aimer.recenter()
                    Haptics.selection()
                } label: {
                    MacScreen(point: point)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Aim preview"))
                .accessibilityValue(Text(Self.describe(point)))
                .accessibilityHint(Text("Double-tap to make where your iPhone points now the centre."))
                Text("Tilt to aim · tap to re-centre")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        } else {
            VStack(spacing: 4) {
                Label("Swipe angle aims", systemImage: "hand.draw")
                    .font(.footnote.weight(.medium))
                if aimer.isReceivingData && model.calibration == nil {
                    Text("Calibrate in Flick-it's settings to aim with tilt.")
                        .font(.caption2)
                }
            }
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
        }
    }

    private static func describe(_ point: NormalizedPoint) -> String {
        let vertical = point.y < 0.34 ? "upper" : (point.y > 0.66 ? "lower" : "middle")
        let horizontal = point.x < 0.34 ? "left" : (point.x > 0.66 ? "right" : "centre")
        if vertical == "middle" && horizontal == "centre" { return "Centre of the screen" }
        return "\(vertical.capitalized) \(horizontal) of the screen"
    }
}

private struct MacScreen: View {
    let point: NormalizedPoint
    private let size = CGSize(width: 128, height: 80)

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(uiColor: .secondarySystemBackground))
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.5), lineWidth: 2)
            Image(systemName: "plus")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .position(x: size.width / 2, y: size.height / 2)
            Circle()
                .fill(Color.accentColor)
                .frame(width: 12, height: 12)
                .position(x: CGFloat(point.x) * size.width, y: CGFloat(point.y) * size.height)
        }
        .frame(width: size.width, height: size.height)
    }
}

private struct ProgressRow: View {
    let title: String
    let detail: String?
    /// Nil shows a spinner.
    let fraction: Double?

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .stroke(Color.secondary.opacity(0.2), lineWidth: 5)
                if let fraction {
                    Circle()
                        .trim(from: 0, to: max(0.001, min(1, fraction)))
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.linear(duration: 0.2), value: fraction)
                } else {
                    ProgressView()
                }
            }
            .frame(width: 44, height: 44)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                    .monospacedDigit()
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            Spacer(minLength: 0)
        }
        .padding()
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }
}
