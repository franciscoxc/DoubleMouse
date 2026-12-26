import AppKit

/// Raw HID counts are not screen pixels: a 1600 DPI mouse moves far more counts per
/// centimetre than the macOS cursor moves points, and macOS applies its own acceleration
/// curve that we never see. Both knobs are here so the blue pointer can be matched to the
/// hardware by feel.
///
/// ponytail: linear ramp to 2x at 40 counts per report. Swap for a lookup table if it
/// still drifts from the system cursor at the extremes.
func scaledDelta(_ delta: CGPoint, sensitivity: Double, acceleration: Bool) -> CGPoint {
    var gain = sensitivity
    if acceleration {
        // Double, not CGFloat: Swift 6.1 (Xcode 16, the CI runner) found the division ambiguous.
        gain *= 1 + Double(min(hypot(delta.x, delta.y), 40)) / 40
    }
    return CGPoint(x: delta.x * gain, y: delta.y * gain)
}

/// The point itself if a display shows it, otherwise the nearest point one does. Clamping to the
/// box around every screen let the pointer wander into the corner an L-shaped arrangement leaves
/// empty, where it was drawn on no display and clicked on nothing.
func pointOnScreens(_ point: CGPoint, screens: [CGRect]) -> CGPoint {
    if screens.isEmpty || screens.contains(where: { $0.contains(point) }) {
        return point
    }
    // One point in from the far edges: a frame does not contain its own maxX and maxY, so a
    // pointer parked exactly there would belong to no screen.
    let nearest = screens.map { frame in
        CGPoint(x: min(max(point.x, frame.minX), frame.maxX - 1), y: min(max(point.y, frame.minY), frame.maxY - 1))
    }
    return nearest.min { hypot($0.x - point.x, $0.y - point.y) < hypot($1.x - point.x, $1.y - point.y) } ?? point
}

/// How many times larger than normal the arrow is drawn, from the size chosen in macOS. The setting
/// is missing, and reads 0, until somebody moves its slider. The slider ends at 4.
func pointerScale(for setting: Double) -> CGFloat {
    CGFloat(min(max(setting, 1), 4))
}

private extension UserDefaults {
    // The property has to be named like the key: that is what makes it observable.
    @objc dynamic var mouseDriverCursorSize: Double { double(forKey: "mouseDriverCursorSize") }
}

final class PointerOverlayController {
    /// One overlay per display. A single window sized to the union of every screen gets moved
    /// onto one display by macOS when "Displays have separate Spaces" is enabled, leaving the
    /// pointer with nowhere to go outside that display.
    private struct Overlay {
        let window: NSWindow
        let view: PointerView
        let frame: CGRect
    }

    private var overlays: [Overlay] = []
    private var isVisible = false

    /// Pointer size, in System Settings under Accessibility > Display. No public API tells it:
    /// NSCursor always hands out the arrow at its normal size.
    private let accessibilitySettings = UserDefaults(suiteName: "com.apple.universalaccess")
    private var pointerSizeObservation: NSKeyValueObservation?
    private var scale: CGFloat = 1 {
        didSet {
            for overlay in overlays {
                overlay.view.scale = scale
            }
        }
    }

    var sensitivity = UserDefaults.standard.object(forKey: "sensitivity") as? Double ?? 1.0 {
        didSet { UserDefaults.standard.set(sensitivity, forKey: "sensitivity") }
    }

    var acceleration = UserDefaults.standard.object(forKey: "acceleration") as? Bool ?? true {
        didSet { UserDefaults.standard.set(acceleration, forKey: "acceleration") }
    }

    /// Screen coordinates. Each view draws in its own space, so it gets the converted point.
    private(set) var secondaryPointerPosition = CGPoint(x: NSScreen.main?.frame.midX ?? 400, y: NSScreen.main?.frame.midY ?? 300)

    init() {
        rebuildOverlays()

        // Plugging in a display or changing resolution adds or removes screens. Rebuild the
        // windows so the pointer can reach every display and nothing is left behind.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.screensChanged()
        }

        // Called again on every change, so both arrows grow together without reopening the app.
        pointerSizeObservation = accessibilitySettings?.observe(\.mouseDriverCursorSize, options: .initial) { [weak self] settings, _ in
            self?.scale = pointerScale(for: settings.mouseDriverCursorSize)
        }
    }

    func show() {
        isVisible = true
        for overlay in overlays {
            overlay.window.orderFrontRegardless()
        }
    }

    func hide() {
        isVisible = false
        for overlay in overlays {
            overlay.window.orderOut(nil)
        }
    }

    func moveSecondary(to point: CGPoint) {
        secondaryPointerPosition = clampedPoint(point)
        syncViewPositions()
    }

    func moveSecondaryBy(_ delta: CGPoint) {
        let scaled = scaledDelta(delta, sensitivity: sensitivity, acceleration: acceleration)
        secondaryPointerPosition = clampedPoint(
            CGPoint(x: secondaryPointerPosition.x + scaled.x, y: secondaryPointerPosition.y - scaled.y)
        )
        syncViewPositions()
    }

    func pulseSecondary() {
        overlays.first { $0.frame.contains(secondaryPointerPosition) }?.view.pulse()
    }

    private func screensChanged() {
        rebuildOverlays()
        secondaryPointerPosition = clampedPoint(secondaryPointerPosition)
        syncViewPositions()
    }

    private func rebuildOverlays() {
        for overlay in overlays {
            overlay.window.orderOut(nil)
        }

        overlays = NSScreen.screens.map { screen in
            let view = PointerView(frame: .zero)
            view.scale = scale
            let window = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isOpaque = false
            window.backgroundColor = .clear
            window.level = .screenSaver
            window.ignoresMouseEvents = true
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            window.contentView = view
            return Overlay(window: window, view: view, frame: screen.frame)
        }

        syncViewPositions()

        if isVisible {
            for overlay in overlays {
                overlay.window.orderFrontRegardless()
            }
        }
    }

    private func syncViewPositions() {
        for overlay in overlays {
            overlay.view.pointerPosition = CGPoint(
                x: secondaryPointerPosition.x - overlay.frame.minX,
                y: secondaryPointerPosition.y - overlay.frame.minY
            )
        }
    }

    private func clampedPoint(_ point: CGPoint) -> CGPoint {
        pointOnScreens(point, screens: overlays.map(\.frame))
    }
}

final class PointerView: NSView {
    /// View coordinates, not screen coordinates.
    var pointerPosition: CGPoint = .zero {
        didSet {
            // Repainting the union of every screen on each HID report is the whole frame
            // budget on a large desktop. Only the arrow and its pulse ever change.
            setNeedsDisplay(dirtyRect(around: oldValue))
            setNeedsDisplay(dirtyRect(around: pointerPosition))
        }
    }

    /// 1 is the normal arrow. The click ring grows with it.
    var scale: CGFloat = 1 {
        didSet {
            blueCursorImage = tintedArrowImage(color: .systemBlue, scale: scale)
            needsDisplay = true
        }
    }

    private var pulseUntil: Date?
    private var blueCursorImage = tintedArrowImage(color: .systemBlue, scale: 1)

    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawPointerImage()
        drawPulseIfNeeded()
    }

    func pulse() {
        pulseUntil = Date().addingTimeInterval(0.35)
        setNeedsDisplay(dirtyRect(around: pointerPosition))
    }

    private func dirtyRect(around point: CGPoint) -> NSRect {
        // Covers the arrow plus the widest pulse ring.
        let reach = 48 * scale
        return NSRect(x: point.x - reach, y: point.y - reach, width: reach * 2, height: reach * 2)
    }

    private func drawPulseIfNeeded() {
        guard let pulseUntil, pulseUntil > Date() else {
            return
        }

        let progress = 1.0 - min(max(pulseUntil.timeIntervalSinceNow / 0.35, 0), 1)
        let radius = (12 + 28 * CGFloat(progress)) * scale
        NSColor.systemBlue.withAlphaComponent(0.45 * (1 - progress)).setStroke()
        let path = NSBezierPath(ovalIn: CGRect(
            x: pointerPosition.x - radius,
            y: pointerPosition.y - radius,
            width: radius * 2,
            height: radius * 2
        ))
        path.lineWidth = 3 * scale
        path.stroke()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
            guard let self else {
                return
            }
            self.setNeedsDisplay(self.dirtyRect(around: self.pointerPosition))
        }
    }

    /// Drawn mirrored so the blue arrow is distinguishable from the system cursor at a glance.
    private func drawPointerImage() {
        let size = blueCursorImage.size
        let hotSpot = NSCursor.arrow.hotSpot
        let rect = NSRect(
            x: pointerPosition.x - (size.width - hotSpot.x * scale),
            y: pointerPosition.y - size.height + hotSpot.y * scale,
            width: size.width,
            height: size.height
        )

        guard let context = NSGraphicsContext.current else {
            blueCursorImage.draw(in: rect)
            return
        }

        context.saveGraphicsState()
        let transform = NSAffineTransform()
        transform.translateX(by: rect.maxX, yBy: rect.minY)
        transform.scaleX(by: -1, yBy: 1)
        transform.concat()
        blueCursorImage.draw(in: NSRect(origin: .zero, size: size))
        context.restoreGraphicsState()
    }
}

/// Drawn at its final size and not stretched afterwards: the system arrow carries versions up to ten
/// times larger, and each size takes the sharp one.
private func tintedArrowImage(color: NSColor, scale: CGFloat) -> NSImage {
    let arrow = NSCursor.arrow.image
    let image = NSImage(size: NSSize(width: arrow.size.width * scale, height: arrow.size.height * scale))
    image.lockFocus()
    let rect = NSRect(origin: .zero, size: image.size)
    arrow.draw(in: rect)
    color.withAlphaComponent(0.85).setFill()
    rect.fill(using: .sourceAtop)
    image.unlockFocus()
    return image
}
