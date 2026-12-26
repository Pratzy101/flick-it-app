import AppKit
import QuartzCore

/// Moves and fades one window along a list of steps, driven by the screen's display link.
///
/// AppKit's own window-frame animation ignores custom timing curves, so the desk drives the
/// frame itself. While running, the animator keeps its window alive; that lets a card finish
/// its exit animation after the desk has let go of it.
@MainActor
final class CardAnimator: NSObject {
    enum Curve {
        case linear
        case easeIn
        case easeOut
        case easeInOut

        func value(at t: Double) -> Double {
            let t = min(1, max(0, t))
            switch self {
            case .linear:
                return t
            case .easeIn:
                return t * t * t
            case .easeOut:
                let u = 1 - t
                return 1 - u * u * u
            case .easeInOut:
                return t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
            }
        }
    }

    struct Step {
        var duration: CFTimeInterval
        var fromOrigin: NSPoint
        var toOrigin: NSPoint
        var fromAlpha: CGFloat = 1
        var toAlpha: CGFloat = 1
        var curve: Curve = .easeOut
        /// Runs when this step reaches its end.
        var onEnd: (@MainActor () -> Void)?
    }

    private var window: NSWindow?
    private var steps: [Step] = []
    private var index = 0
    private var stepStart: CFTimeInterval = 0
    private var link: CADisplayLink?
    private var completion: (@MainActor () -> Void)?

    var isRunning: Bool { link != nil }

    /// Starts the steps from the first one's starting state. Any running animation is cancelled.
    func run(
        _ steps: [Step],
        on window: NSWindow,
        screen: NSScreen?,
        completion: (@MainActor () -> Void)? = nil
    ) {
        cancel()
        guard let first = steps.first else {
            completion?()
            return
        }
        guard let screen = screen ?? NSScreen.main ?? NSScreen.screens.first else {
            // No display to sync with: jump to the end.
            for step in steps {
                apply(step, progress: 1, to: window)
                step.onEnd?()
            }
            completion?()
            return
        }
        self.window = window
        self.steps = steps
        self.index = 0
        self.completion = completion
        apply(first, progress: 0, to: window)
        stepStart = CACurrentMediaTime()
        let link = screen.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// Stops where the window is now. No callbacks run.
    func cancel() {
        link?.invalidate()
        link = nil
        window = nil
        steps = []
        index = 0
        completion = nil
    }

    /// Jumps to the final state and runs every callback that has not run yet.
    func finish() {
        guard isRunning, let window else { return }
        let remaining = Array(steps[index...])
        let done = completion
        link?.invalidate()
        link = nil
        steps = []
        index = 0
        completion = nil
        for step in remaining {
            apply(step, progress: 1, to: window)
            step.onEnd?()
        }
        done?()
        self.window = nil
    }

    @objc private func tick(_ sender: CADisplayLink) {
        guard let window, index < steps.count else {
            cancel()
            return
        }
        let now = CACurrentMediaTime()
        var step = steps[index]
        var t = step.duration > 0 ? (now - stepStart) / step.duration : 1
        while t >= 1 {
            apply(step, progress: 1, to: window)
            step.onEnd?()
            guard isRunning else { return } // a callback cancelled us
            index += 1
            if index >= steps.count {
                complete(window)
                return
            }
            stepStart += step.duration
            step = steps[index]
            t = step.duration > 0 ? (now - stepStart) / step.duration : 1
        }
        apply(step, progress: t, to: window)
    }

    private func complete(_ window: NSWindow) {
        let done = completion
        link?.invalidate()
        link = nil
        steps = []
        index = 0
        completion = nil
        // `window` is still retained by this frame, so the completion can close it safely.
        done?()
        self.window = nil
    }

    private func apply(_ step: Step, progress: Double, to window: NSWindow) {
        let e = CGFloat(step.curve.value(at: progress))
        let x = step.fromOrigin.x + (step.toOrigin.x - step.fromOrigin.x) * e
        let y = step.fromOrigin.y + (step.toOrigin.y - step.fromOrigin.y) * e
        window.setFrameOrigin(NSPoint(x: x, y: y))
        if step.fromAlpha != step.toAlpha {
            window.alphaValue = step.fromAlpha + (step.toAlpha - step.fromAlpha) * e
        } else if window.alphaValue != step.toAlpha {
            window.alphaValue = step.toAlpha
        }
    }
}
