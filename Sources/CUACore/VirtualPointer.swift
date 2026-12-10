import AppKit
import ApplicationServices

/// The pointer is a *presentation*, never an input source. Keeping it separate
/// from ActionBridge prevents visualization from changing delivery semantics.
public enum VirtualPointerEffect {
    case hover
    case click
    case drag
}

/// A small, click-through panel above the target window. It is only ordered on
/// screen while that window's app is frontmost; `order(_:relativeTo:)` affects
/// our panel, not the target window, and never activates either application.
public final class VirtualPointer {
    private let panel: NSPanel
    private let pointerView = VirtualPointerView()
    private var pid: pid_t?
    private var point = CGPoint.zero
    private var targetFrame = CGRect.zero
    private var targetWindow = 0
    private var activationObserver: NSObjectProtocol?
    /// Re-asserts the panel while it is anchored. Ordering a window is not
    /// durable: the window server, a Space switch, a missed activation
    /// notification or an occluded/relaunched target window can drop it. This
    /// cheap heartbeat is what actually keeps the pointer on screen after an
    /// action finishes, and it hides it again as soon as focus moves away.
    private var ticker: Timer?
    /// True once a real pointer position has been established for `pid`. While
    /// anchored, the marker stays on screen at that spot for as long as the user
    /// keeps looking at the target app — it does not disappear when the action
    /// that produced it finishes. Only looking at a different app hides it.
    private var anchored = false


    public init() {
        _ = NSApplication.shared
        panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 40, height: 40),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        // A cross-process panel must use a higher level to composite above the
        // target app's window. render() orders it relative to that window and
        // hides it whenever that app is not frontmost.
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = pointerView
        panel.isReleasedWhenClosed = false
        panel.orderOut(nil)
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            // The activation notification can arrive before `frontmostApplication`
            // reflects the new app; re-render on the next run-loop turn so the
            // panel follows the app the user actually switched to.
            DispatchQueue.main.async { self?.render() }
        }
        let heartbeat = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in
            guard let self, self.anchored, self.pid != nil else { return }
            self.render()
        }
        RunLoop.main.add(heartbeat, forMode: .common)
        ticker = heartbeat
    }

    deinit {
        ticker?.invalidate()
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
        }
    }

    /// Remember the target without inventing a pointer position on a state read.
    public func track(pid: pid_t, frame: CGRect?, windowNumber: CGWindowID?) {
        performOnMain {
            self.adopt(pid: pid, frame: frame, windowNumber: windowNumber)
            self.render()
        }
    }

    /// Direct updates used at each step of an actual drag. The main thread is
    /// free while MCP work runs on its worker, so AppKit can draw every step.
    public func update(pid: pid_t, point: CGPoint, frame: CGRect?, windowNumber: CGWindowID?,
                       effect: VirtualPointerEffect) {
        performOnMain {
            self.adopt(pid: pid, frame: frame, windowNumber: windowNumber)
            self.point = point
            self.anchored = true
            self.pointerView.effect = effect
            self.render()
        }
    }

    /// Visually travel to the destination, rather than teleporting, for actions
    /// whose underlying delivery is a single AXPress or AXValue write.
    public func move(pid: pid_t, to destination: CGPoint, frame: CGRect?, windowNumber: CGWindowID?,
                     effect: VirtualPointerEffect = .hover) async {
        let start: CGPoint = await MainActor.run {
            (self.pid == pid && self.anchored) ? self.point : destination
        }
        let steps = 12
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            let eased = 1 - pow(1 - t, 3)
            let p = CGPoint(x: start.x + (destination.x - start.x) * eased,
                            y: start.y + (destination.y - start.y) * eased)
            await MainActor.run {
                self.adopt(pid: pid, frame: frame, windowNumber: windowNumber)
                self.point = p
                self.anchored = true
                self.pointerView.effect = effect
                self.render()
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    public func flash(_ effect: VirtualPointerEffect) async {
        await MainActor.run {
            self.pointerView.effect = effect
            self.render()
        }
        try? await Task.sleep(nanoseconds: 450_000_000)
        await MainActor.run {
            self.pointerView.effect = .hover
            self.render()
        }
    }

    /// Dismiss the pointer for good. The heartbeat must not resurrect it, so
    /// this forgets the anchor as well as ordering the panel out; the next real
    /// action on an app establishes a fresh one.
    public func dismiss() {
        performOnMain {
            self.anchored = false
            self.pid = nil
            self.point = .zero
            self.panel.orderOut(nil)
        }
    }

    private func performOnMain(_ body: @escaping () -> Void) {
        if Thread.isMainThread { body() }
        else { DispatchQueue.main.async(execute: body) }
    }

    /// Point the marker at an app/window without dropping anchor info that a
    /// later call omitted. A `nil` frame or a `0` window id means "I don't have
    /// one this time", not "forget the one you had" — forgetting it was what made
    /// the pointer vanish the moment an action finished.
    private func adopt(pid: pid_t, frame: CGRect?, windowNumber: CGWindowID?) {
        if self.pid != pid {
            self.pid = pid
            self.anchored = false
            self.point = .zero
        }
        if let frame, frame.width > 0, frame.height > 0 { self.targetFrame = frame }
        if let windowNumber, windowNumber != 0 { self.targetWindow = Int(windowNumber) }
    }

    /// Keep the arrow inside the tracked window so a click near an edge still
    /// leaves a visible marker instead of one parked off-screen.
    private func clamped(_ p: CGPoint) -> CGPoint {
        let inset: CGFloat = 6
        let f = targetFrame
        guard f.width > 0, f.height > 0 else { return p }
        return CGPoint(x: min(max(p.x, f.minX + inset), f.maxX - inset),
                       y: min(max(p.y, f.minY + inset), f.maxY - inset))
    }

    /// The visibility rule, as a pure function so it can be asserted directly
    /// without ordering a window or activating anything.
    ///
    /// The pointer is shown only when the target app is the one the user is
    /// already looking at, and only after a real position has been anchored for
    /// it. It never causes activation: `frontmostPID` is read, never written, and
    /// the panel is a non-activating NSPanel that cannot become key. A window id
    /// is not required — a valid frame is enough to place the marker.
    public static func shouldShow(targetPID: pid_t, frontmostPID: pid_t?,
                                  anchored: Bool, targetFrame: CGRect) -> Bool {
        guard frontmostPID == targetPID, anchored,
              targetFrame.width > 0, targetFrame.height > 0 else { return false }
        return true
    }

    private func render() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.render() }
            return
        }
        guard let pid,
              Self.shouldShow(targetPID: pid,
                              frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                              anchored: anchored,
                              targetFrame: targetFrame),
              let primaryHeight = NSScreen.screens.first?.frame.maxY else {
            if panel.isVisible { panel.orderOut(nil) }
            return
        }
        // CoreGraphics uses a top-left primary-screen origin; AppKit bottom-left.
        let p = clamped(point)
        let y = primaryHeight - p.y
        panel.setFrame(CGRect(x: p.x - 5, y: y - 35, width: 40, height: 40), display: false)
        pointerView.needsDisplay = true
        // Front of the floating level even while our app is inactive, without
        // becoming key or activating anything. Then, when the target window is
        // known, prefer sitting directly above that window.
        panel.orderFrontRegardless()
        if targetWindow > 0 {
            panel.order(.above, relativeTo: targetWindow)
        }
    }
}

private final class VirtualPointerView: NSView {
    var effect: VirtualPointerEffect = .hover {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        let color = NSColor(calibratedRed: 0.08, green: 0.72, blue: 1.0, alpha: 0.96)
        let arrow = NSBezierPath()
        arrow.move(to: NSPoint(x: 5, y: 35))
        arrow.line(to: NSPoint(x: 5, y: 12))
        arrow.line(to: NSPoint(x: 12, y: 18))
        arrow.line(to: NSPoint(x: 17, y: 8))
        arrow.line(to: NSPoint(x: 23, y: 11))
        arrow.line(to: NSPoint(x: 18, y: 21))
        arrow.line(to: NSPoint(x: 28, y: 21))
        arrow.close()
        arrow.lineJoinStyle = .round
        NSColor.white.withAlphaComponent(0.95).setStroke()
        arrow.lineWidth = 3.5
        arrow.stroke()
        color.setFill()
        arrow.fill()
        NSColor(calibratedWhite: 0.05, alpha: 0.9).setStroke()
        arrow.lineWidth = 1.2
        arrow.stroke()

        if effect != .hover {
            let ring = NSBezierPath(ovalIn: CGRect(x: 1, y: 24, width: effect == .click ? 17 : 13,
                                                    height: effect == .click ? 17 : 13))
            color.setStroke()
            ring.lineWidth = effect == .click ? 3 : 2
            ring.stroke()
        }
    }
}
