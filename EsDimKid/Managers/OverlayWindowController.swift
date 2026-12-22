import AppKit

private enum OverlayConstants {
    static let screenCornerRadius: CGFloat = 0.0
    // macOS 26 chrome (incl. Messages) renders with ~12pt continuous corners;
    // 10pt circular left a visible dim halo at the corners.
    static let windowCornerRadius: CGFloat = 12.0
    static let defaultIntensity: Double = 0.35
    static let maxBlurRadius: Double = 30.0
    static let blurPerformanceThreshold: Double = 0.3
    static let reducedScale: CGFloat = 0.25
    static let fullScale: CGFloat = 1.0
    static let saturationMultiplier: Double = 0.8
    static let maxBleedAmount: Double = 15.0
    static let bleedMultiplier: Double = 0.5
    static let blurVisibilityThreshold: Double = 0.005
    static let defaultOverlayColor = NSColor(red: 0.05, green: 0.05, blue: 0.05, alpha: 1.0)
}

// MARK: - Continuous rounded rect (squircle) path

private extension CGMutablePath {
    /// Append a continuous rounded rectangle (Apple-style squircle) to the path.
    /// The fillet extends ~1.528× the nominal radius along each edge and uses
    /// bezier control points that pull curvature toward the corner, approximating
    /// `CALayer.cornerCurve = .continuous`. Not bit-exact, but visually matches
    /// macOS window chrome far better than a circular arc of the same nominal radius.
    func addSquircle(in rect: CGRect, cornerRadius: CGFloat) {
        let limit = min(rect.width, rect.height) / 2
        let r = min(max(cornerRadius, 0), limit)
        guard r > 0, !rect.isEmpty else {
            addRect(rect)
            return
        }

        let a = min(r * 1.528665, limit)          // fillet length along each edge
        let c = a * 0.37                           // bezier control offset from fillet endpoint

        let x1 = rect.minX, x2 = rect.maxX
        let y1 = rect.minY, y2 = rect.maxY

        move(to: CGPoint(x: x1 + a, y: y1))
        addLine(to: CGPoint(x: x2 - a, y: y1))
        addCurve(
            to: CGPoint(x: x2, y: y1 + a),
            control1: CGPoint(x: x2 - c, y: y1),
            control2: CGPoint(x: x2, y: y1 + c)
        )
        addLine(to: CGPoint(x: x2, y: y2 - a))
        addCurve(
            to: CGPoint(x: x2 - a, y: y2),
            control1: CGPoint(x: x2, y: y2 - c),
            control2: CGPoint(x: x2 - c, y: y2)
        )
        addLine(to: CGPoint(x: x1 + a, y: y2))
        addCurve(
            to: CGPoint(x: x1, y: y2 - a),
            control1: CGPoint(x: x1 + c, y: y2),
            control2: CGPoint(x: x1, y: y2 - c)
        )
        addLine(to: CGPoint(x: x1, y: y1 + a))
        addCurve(
            to: CGPoint(x: x1 + a, y: y1),
            control1: CGPoint(x: x1, y: y1 + c),
            control2: CGPoint(x: x1 + c, y: y1)
        )
        closeSubpath()
    }
}

/// Manages overlay windows for dimming inactive areas of the screen.
/// Creates one overlay window per display, handling multi-monitor setups.
@MainActor
final class OverlayWindowController {
    private var overlayWindows: [NSScreen: OverlayWindow] = [:]
    var animationDuration: Double = 0.3

    private var isShowing = false
    private var currentIntensity: Double = OverlayConstants.defaultIntensity
    private var currentColor: NSColor = OverlayConstants.defaultOverlayColor
    private var currentDimmingStyle: DimmingStyle = .dim
    private var currentBlurRadius: Double = 0.5

    init() {
        setupOverlays()
    }

    // MARK: - Public Methods

    func show() {
        guard !isShowing else { return }
        isShowing = true

        for (_, window) in overlayWindows {
            window.orderFront(nil)
            animateFadeIn(window)
        }
    }

    func hide() {
        guard isShowing else { return }
        isShowing = false

        for (_, window) in overlayWindows {
            animateFadeOut(window) { [weak self] in
                Task { @MainActor in
                    guard self?.isShowing != true else { return }
                    window.orderOut(nil)
                }
            }
        }
    }

    func setIntensity(_ intensity: Double) {
        currentIntensity = intensity
        for (_, window) in overlayWindows {
            window.overlayView.intensity = intensity
        }
    }

    func setColor(_ color: NSColor) {
        currentColor = color
        for (_, window) in overlayWindows {
            window.overlayView.color = color
        }
    }

    func setDimmingStyle(_ style: DimmingStyle) {
        currentDimmingStyle = style
        for (_, window) in overlayWindows {
            window.overlayView.dimmingStyle = style
        }
    }

    func setBlurRadius(_ radius: Double) {
        currentBlurRadius = radius
        for (_, window) in overlayWindows {
            window.overlayView.blurRadius = radius
        }
    }

    func updateMask(for windowFrame: CGRect?) {
        guard let frame = windowFrame else {
            // No active window - dim everything or show no mask
            for (_, window) in overlayWindows {
                window.overlayView.activeWindowFrames = []
            }
            return
        }

        updateMask(for: [frame])
    }

    func updateMask(for windowFrames: [CGRect]) {
        for (screen, window) in overlayWindows {
            // Convert frames to screen-local coordinates
            let localFrames = windowFrames.compactMap { frame -> CGRect? in
                // Check if the window intersects with this screen
                guard frame.intersects(screen.frame) else { return nil }

                // Convert to screen-local coordinates
                var localFrame = frame
                localFrame.origin.x -= screen.frame.origin.x
                localFrame.origin.y -= screen.frame.origin.y

                return localFrame
            }

            window.overlayView.activeWindowFrames = localFrames
        }
    }

    func updateForScreenChanges() {
        // Remove overlays for disconnected screens
        let currentScreens = Set(NSScreen.screens)
        for screen in overlayWindows.keys where !currentScreens.contains(screen) {
            overlayWindows[screen]?.close()
            overlayWindows.removeValue(forKey: screen)
        }

        // Add overlays for new screens
        for screen in currentScreens where overlayWindows[screen] == nil {
            let window = createOverlayWindow(for: screen)
            overlayWindows[screen] = window
            if isShowing {
                window.orderFront(nil)
            }
        }

        // Update existing overlay positions
        for (screen, window) in overlayWindows {
            window.setFrame(screen.frame, display: true)
        }
    }

    // MARK: - Private Methods

    private func setupOverlays() {
        for screen in NSScreen.screens {
            let window = createOverlayWindow(for: screen)
            overlayWindows[screen] = window
        }
    }

    private func createOverlayWindow(for screen: NSScreen) -> OverlayWindow {
        let window = OverlayWindow(screen: screen)
        window.overlayView.intensity = currentIntensity
        window.overlayView.color = currentColor
        window.overlayView.dimmingStyle = currentDimmingStyle
        window.overlayView.blurRadius = currentBlurRadius
        return window
    }

    private func animateFadeIn(_ window: OverlayWindow) {
        let shouldAnimate = animationDuration > 0 && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if shouldAnimate {
            window.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = animationDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                window.animator().alphaValue = 1
            }
        } else {
            window.alphaValue = 1
        }
    }

    private func animateFadeOut(_ window: OverlayWindow, completion: @escaping @Sendable () -> Void) {
        let shouldAnimate = animationDuration > 0 && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if shouldAnimate {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = animationDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                window.animator().alphaValue = 0
            }, completionHandler: completion)
        } else {
            window.alphaValue = 0
            completion()
        }
    }
}

// MARK: - OverlayWindow

class OverlayWindow: NSWindow, NSWindowDelegate {
    var overlayView: OverlayView!

    convenience init(screen: NSScreen) {
        self.init(
            contentRect: screen.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )

        self.delegate = self

        // Programmatic NSWindows default to isReleasedWhenClosed; ARC owns these
        // windows, so close() must not release them out from under AppKit.
        self.isReleasedWhenClosed = false

        overlayView = OverlayView(frame: screen.frame)

        // Configure window for basic overlay behavior
        self.hasShadow = false
        self.ignoresMouseEvents = true
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]

        // Set window level ABOVE normal windows so overlay is visible
        // The active window will be "cut out" via masking
        self.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.normalWindow)) + 1)

        self.contentView = overlayView

        // Move to correct screen
        self.setFrame(screen.frame, display: true)

        // Configure window for CABackdropLayer behind-window blur
        // This MUST be called after contentView is set and backdrop layer exists
        WindowBlurHelper.configureWindowForBlur(self)
    }

    // Reapply CGS tags after live resize (they get reset)
    func windowDidEndLiveResize(_ notification: Notification) {
        WindowBlurHelper.applySwipeTag(to: self)
    }
}

// MARK: - OverlayView

class OverlayView: NSView {
    var intensity: Double = OverlayConstants.defaultIntensity {
        didSet { updateDimFill() }
    }

    var color: NSColor = OverlayConstants.defaultOverlayColor {
        didSet { updateDimFill() }
    }

    var activeWindowFrames: [CGRect] = [] {
        didSet { updatePaths() }
    }

    var dimmingStyle: DimmingStyle = .dim {
        didSet {
            updateBlurVisibility()
            updateDimVisibility()
        }
    }

    var blurRadius: Double = 0.5 {
        didSet { updateBlurRadius() }
    }

    private var backdropLayer: CALayer?
    private let dimLayer = CAShapeLayer()
    private let blurMaskLayer = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupView()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupView()
    }

    private func setupView() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.cornerRadius = OverlayConstants.screenCornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        // Dim fill: reusable shape layer. We never call needsDisplay / draw(_:)
        // anymore — both dim fill and blur mask just swap their `path` on
        // window switches, which is cheap and avoids full-screen rasterization.
        dimLayer.frame = bounds
        dimLayer.fillRule = .evenOdd
        dimLayer.actions = ["path": NSNull(), "fillColor": NSNull(), "hidden": NSNull()]
        layer?.addSublayer(dimLayer)
        updateDimFill()
        updateDimVisibility()

        // Blur backdrop layer (private API) stacked above dim so blur shows
        // on top of the dim color in the non-active region.
        if let backdrop = BackdropLayerHelper.createBackdropLayer() {
            backdrop.frame = bounds
            backdrop.cornerRadius = OverlayConstants.screenCornerRadius
            backdrop.cornerCurve = .continuous
            backdropLayer = backdrop
            layer?.addSublayer(backdrop)

            blurMaskLayer.frame = bounds
            blurMaskLayer.fillRule = .evenOdd
            blurMaskLayer.actions = ["path": NSNull()]

            updateBlurRadius()
        }

        updatePaths()
        updateBlurVisibility()
    }

    private func updateBlurRadius() {
        guard let backdrop = backdropLayer else { return }

        // Scale: 0% = 0 blur, 100% = max blur radius
        // Using gentler curve (power of 2) for smoother low-end control
        let radius = pow(blurRadius, 2.0) * OverlayConstants.maxBlurRadius
        BackdropLayerHelper.setBlurRadius(backdrop, radius: CGFloat(radius))

        // Scale saturation from 1.0 (no change) at 0% to 1.8 at 100%
        let saturation = 1.0 + (blurRadius * OverlayConstants.saturationMultiplier)
        BackdropLayerHelper.setSaturation(backdrop, amount: CGFloat(saturation))

        // Dynamically adjust scale for performance at high blur levels
        // At low blur, use full resolution to avoid downsampling artifacts
        // At high blur, use quarter resolution for better performance
        let scale: CGFloat = blurRadius > OverlayConstants.blurPerformanceThreshold
            ? OverlayConstants.reducedScale
            : OverlayConstants.fullScale
        BackdropLayerHelper.setScale(backdrop, scale: scale)

        // Adjust bleed amount based on blur radius
        let bleed = radius > 0
            ? min(radius * OverlayConstants.bleedMultiplier, OverlayConstants.maxBleedAmount)
            : 0.0
        BackdropLayerHelper.setBleedAmount(backdrop, amount: CGFloat(bleed))

        // Update visibility
        updateBlurVisibility()
    }

    private func updateBlurVisibility() {
        // Hide blur completely when radius is effectively 0 or style doesn't include blur
        let showBlur = dimmingStyle.hasBlur && blurRadius > OverlayConstants.blurVisibilityThreshold
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer?.isHidden = !showBlur
        CATransaction.commit()
    }

    private func updateDimVisibility() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimLayer.isHidden = !dimmingStyle.hasDim
        CATransaction.commit()
    }

    private func updateDimFill() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimLayer.fillColor = color.withAlphaComponent(intensity).cgColor
        CATransaction.commit()
    }

    /// Builds the dim/cutout path and applies it to both the dim fill and the
    /// blur mask in one CATransaction. The view's layer has `cornerRadius` +
    /// `cornerCurve = .continuous` + `masksToBounds`, so the outer bound is
    /// clipped to a squircle automatically — the path itself just needs the
    /// full rect plus cutouts for active windows.
    private func updatePaths() {
        let path = CGMutablePath()
        path.addRect(bounds)

        for frame in activeWindowFrames {
            let clipped = frame.intersection(bounds)
            if !clipped.isEmpty {
                path.addSquircle(in: clipped, cornerRadius: OverlayConstants.windowCornerRadius)
            }
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimLayer.path = path

        if let backdrop = backdropLayer {
            if activeWindowFrames.isEmpty {
                backdrop.mask = nil
            } else {
                blurMaskLayer.path = path
                if backdrop.mask !== blurMaskLayer {
                    backdrop.mask = blurMaskLayer
                }
            }
        }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dimLayer.frame = bounds
        backdropLayer?.frame = bounds
        blurMaskLayer.frame = bounds
        CATransaction.commit()
        updatePaths()
    }

    override var isFlipped: Bool {
        false
    }
}
