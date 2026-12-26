import AppKit
import FlickCore
import Observation
import SwiftUI

/// Shows `model.toasts` in a non-activating floating panel at the top right of the main
/// screen. The panel is hidden whenever there are no toasts.
///
/// Rows have a fixed height, so the panel size is plain arithmetic on the toast count and
/// never waits on SwiftUI layout.
@MainActor
final class ToastController {
    private let model: AppModel
    private let panel: NSPanel
    private var screenObserver: (any NSObjectProtocol)?
    private var shownCount = 0
    private var announced: Set<UUID> = []

    init(model: AppModel) {
        self.model = model
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false // each toast draws its own
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.isExcludedFromWindowsMenu = true
        panel.title = "Flick-it Notices"

        let hosting = FirstMouseHostingView(rootView: ToastStack(model: model))
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        self.panel = panel

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.layout(force: true) }
        }
        observe()
    }

    /// Re-arms observation every time `model.toasts` changes.
    private func observe() {
        withObservationTracking {
            _ = model.toasts
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
        layout(force: false)
        announceNewDecisions()
    }

    private func layout(force: Bool) {
        let count = min(model.toasts.count, ToastMetrics.maxVisible)
        guard force || count != shownCount else { return }
        shownCount = count
        guard count > 0, let screen = NSScreen.main ?? NSScreen.screens.first else {
            panel.orderOut(nil)
            return
        }
        let size = ToastMetrics.panelSize(for: count)
        let visible = screen.visibleFrame
        let frame = NSRect(
            x: visible.maxX - size.width - 4,
            y: visible.maxY - size.height - 4,
            width: size.width,
            height: size.height
        )
        panel.setFrame(frame, display: true)
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    /// VoiceOver users can't see the panel appear, so say when an item is waiting for a decision.
    private func announceNewDecisions() {
        let current = Set(model.toasts.map(\.id))
        announced.formIntersection(current)
        for toast in model.toasts where toast.state == .awaitingDecision && !announced.contains(toast.id) {
            announced.insert(toast.id)
            let message = "\(toast.subtitle) wants to send \(toast.kind.displayName.lowercased()) \(toast.title). Accept or decline in the notice at the top right of the screen."
            NSAccessibility.post(
                element: panel,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: message,
                    .priority: NSAccessibilityPriorityLevel.high.rawValue,
                ]
            )
        }
    }
}

// MARK: - Metrics

enum ToastMetrics {
    static let width: CGFloat = 320
    static let rowHeight: CGFloat = 90
    static let spacing: CGFloat = 8
    /// Room around the stack for the toasts' shadows.
    static let padding: CGFloat = 14
    static let maxVisible = 4

    static func panelSize(for count: Int) -> CGSize {
        let rows = CGFloat(max(count, 1))
        return CGSize(
            width: width + padding * 2,
            height: rows * rowHeight + (rows - 1) * spacing + padding * 2
        )
    }
}

// MARK: - Views

/// Newest toast on top.
struct ToastStack: View {
    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let toasts = Array(model.toasts.suffix(ToastMetrics.maxVisible).reversed())
        VStack(spacing: ToastMetrics.spacing) {
            ForEach(toasts) { toast in
                ToastRow(toast: toast, model: model)
                    .transition(rowTransition)
            }
        }
        .padding(ToastMetrics.padding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(rowAnimation, value: toasts.map(\.id))
    }

    private var rowTransition: AnyTransition {
        reduceMotion
            ? AnyTransition.opacity
            : AnyTransition.move(edge: .trailing).combined(with: AnyTransition.opacity)
    }

    private var rowAnimation: Animation {
        reduceMotion ? Animation.easeInOut(duration: 0.15) : Animation.snappy
    }
}

struct ToastRow: View {
    let toast: AppModel.Toast
    let model: AppModel

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: toast.kind.symbolName)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 30, height: 30)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: toast.title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    badge
                }
                Text(verbatim: toast.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                detail
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)
            }
        }
        .padding(12)
        .frame(width: ToastMetrics.width, height: ToastMetrics.rowHeight, alignment: .topLeading)
        .background {
            shape.fill(Color(nsColor: .windowBackgroundColor).opacity(0.6))
            shape.fill(.regularMaterial)
        }
        .overlay {
            shape.strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "\(toast.kind.displayName) \(toast.title), \(toast.subtitle)"))
    }

    @ViewBuilder
    private var badge: some View {
        switch toast.state {
        case .receiving:
            Text(progress, format: .percent.precision(.fractionLength(0)))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
        case .landed:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(Color(nsColor: .systemGreen))
                .accessibilityLabel("Landed")
        case .failed:
            Button {
                model.dismissToast(toast.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Dismiss")
        case .awaitingDecision:
            EmptyView()
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch toast.state {
        case .awaitingDecision:
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Decline") {
                    model.decide(offerID: toast.id, accept: false)
                }
                Button("Accept") {
                    model.decide(offerID: toast.id, accept: true)
                }
                .buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
        case .receiving:
            ProgressView(value: progress)
                .progressViewStyle(.linear)
                .controlSize(.small)
                .accessibilityLabel("Receiving")
        case .landed:
            Text("Landed on your desk")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        case .failed(let message):
            Text(verbatim: message)
                .font(.system(size: 11))
                .foregroundStyle(Color(nsColor: .systemRed))
                .lineLimit(2)
        }
    }

    private var progress: Double {
        toast.progress.isFinite ? min(1, max(0, toast.progress)) : 0
    }
}
