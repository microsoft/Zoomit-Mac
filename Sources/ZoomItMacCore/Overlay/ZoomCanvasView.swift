import AppKit

@MainActor
final class ZoomCanvasView: NSView {
    private var capturedFrame: CapturedFrame
    private let viewportController: ZoomViewportController
    private let annotationController: AnnotationController
    private let userSelectedResourceAccess: UserSelectedResourceAccess
    private let settingsStore: SettingsStore
    private let permissionService: PermissionService
    private let commandSink: (AppCommand) -> Void
    private var latestCursorLocation: CGPoint?
    private var pointerViewPoint: CGPoint = .zero
    private var isDrawingMode = false
    private var isStroking = false
    /// The tool of the in-progress stroke, used to hide the pen cursor while a
    /// shape (line/arrow/rectangle/ellipse) is being dragged out.
    private var activeStrokeTool: AnnotationTool?
    private var cursorHidden = false
    private var postTypingCursorAnchorOffset: CGPoint?
    /// While interactive live zoom is on, the overlay is click-through and a
    /// global monitor tracks the real cursor so the magnified view follows it.
    private var liveMouseMonitor: Any?
    private var drawingRightClickMonitor: Any?
    private var drawingGlobalRightClickMonitor: Any?
    private var liveZoomClickThrough = false
    /// Region-snip state: while active, a drag selects a rectangle of the
    /// current viewport to copy or save.
    private var isSelectingRegion = false
    private var regionAction: SnipAction = .copyImage
    private var regionAnchor: CGPoint?
    private var regionRect: CGRect = .zero
    private var regionCursorLease: CrosshairCursorLease?
    private var onRegionSnipFinished: (() -> Void)?
    private var regionDictationKeyGate = SnipDictationKeyGate()
    private var regionDictationSession: SnipDictationSession?
    private var regionDictationBadge: SnipDictationBadge?
    private var regionPendingDictationImage: CGImage?
    private var regionSelectionLocked = false
    private var regionErrorDismissTask: Task<Void, Never>?
    private var regionDictationGeneration = 0
    private var scrollZoomAccumulator: CGFloat = 0
    private let smoothImage: Bool

    private enum BlankScreen {
        case black
        case white

        var fillColor: NSColor {
            switch self {
            case .black: return .black
            case .white: return .white
            }
        }
    }
    private var blankScreen: BlankScreen?

    var interactionMode: AppMode = .staticZoom {
        didSet {
            let leftTypingMode = oldValue == .typing && interactionMode != .typing
            if leftTypingMode {
                discardComposition()
                anchorCursorAfterTyping()
            }
            switch interactionMode {
            case .typing:
                let wasDrawing = isDrawingMode
                exitDrawingMode(restoreCursor: false)
                // When coming from drawing, the pen dot is already tracked in
                // pointerViewPoint; exitDrawingMode warps the system cursor, so
                // don't re-read the mouse. Otherwise sync to the real cursor so
                // the caret appears under it and doesn't jump on the first move.
                if !wasDrawing, let window {
                    let windowPoint = window.convertPoint(fromScreen: NSEvent.mouseLocation)
                    pointerViewPoint = convert(windowPoint, from: nil)
                }
                // Place the caret at the current cursor position, like ZoomIt.
                let insertion = contentPoint(forViewPoint: pointerViewPoint)
                annotationController.setInsertionPoint(insertion)
            case .drawOnly:
                // Draw-without-zoom starts already in drawing mode so the first
                // click begins a stroke immediately. Returning from typing also
                // restores the drawn cursor, but without warping through the old
                // zoom anchor.
                enterDrawingMode()
            default:
                break
            }
            updateLiveZoomInteractivity()
            needsDisplay = true
        }
    }

    init(
        frame frameRect: CGRect,
        capturedFrame: CapturedFrame,
        viewportController: ZoomViewportController,
        annotationController: AnnotationController,
        smoothImage: Bool,
        userSelectedResourceAccess: UserSelectedResourceAccess,
        settingsStore: SettingsStore,
        permissionService: PermissionService,
        commandSink: @escaping (AppCommand) -> Void
    ) {
        self.capturedFrame = capturedFrame
        self.viewportController = viewportController
        self.annotationController = annotationController
        self.smoothImage = smoothImage
        self.userSelectedResourceAccess = userSelectedResourceAccess
        self.settingsStore = settingsStore
        self.permissionService = permissionService
        self.commandSink = commandSink
        super.init(frame: frameRect)
        // Anchor the initial zoom on the current cursor position so the view
        // does not jump when the mouse first moves after the hotkey activates.
        latestCursorLocation = NSEvent.mouseLocation
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Replaces the displayed screen image with a freshly captured live frame.
    /// Used by live zoom, where the magnified content keeps updating instead of
    /// being a frozen snapshot. The display geometry is unchanged, so only the
    /// pixels are swapped and a redraw is requested.
    func updateLiveImage(_ image: CGImage) {
        capturedFrame.image = image
        needsDisplay = true
    }

    /// Toggles drawing mode from outside (e.g. the draw hotkey while live
    /// zoomed): it arms drawing if idle, or leaves drawing mode if already on,
    /// without changing magnification.
    func toggleDrawingMode() {
        if isDrawingMode {
            exitDrawingMode()
        } else {
            enterDrawingMode()
        }
        needsDisplay = true
    }

    override var acceptsFirstResponder: Bool { true }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        context.interpolationQuality = smoothImage ? .high : .none

        let source = viewportController.sourceRect(for: bounds, cursorLocation: latestCursorLocation)

        if let blankScreen {
            // Sketch-pad mode: replace the captured screen with a solid color.
            context.setFillColor(blankScreen.fillColor.cgColor)
            context.fill(bounds)
        } else {
            context.setFillColor(NSColor.black.cgColor)
            context.fill(bounds)

            let scaledSource = source.applying(CGAffineTransform(scaleX: capturedFrame.display.scaleFactor, y: capturedFrame.display.scaleFactor))

            // The view is flipped (top-left origin) so annotations share the same
            // coordinate space as the captured image. A CGImage draws upside down in
            // a flipped context, so flip vertically around the bounds while drawing it.
            context.saveGState()
            context.translateBy(x: 0, y: bounds.height)
            context.scaleBy(x: 1, y: -1)
            if let cropped = capturedFrame.image.cropping(to: scaledSource) {
                context.draw(cropped, in: bounds)
            } else {
                context.draw(capturedFrame.image, in: bounds)
            }
            context.restoreGState()
        }

        context.saveGState()
        context.concatenate(viewportController.contentToDestinationTransform(source: source, destinationBounds: bounds))
        annotationController.render(in: context, bounds: bounds)
        if interactionMode == .typing {
            drawTypingCaret(in: context, source: source)
        }
        context.restoreGState()

        if isDrawingMode && !isDrawingShapeStroke {
            drawCursorIndicator(in: context, source: source)
        }

        if isSelectingRegion {
            drawRegionSelection(in: context)
        }
    }

    /// True while the user is actively dragging out a shape, where the pen dot
    /// would just clutter the shape being drawn.
    private var isDrawingShapeStroke: Bool {
        guard isStroking, let tool = activeStrokeTool else { return false }
        switch tool {
        case .line, .arrow, .rectangle, .ellipse:
            return true
        default:
            return false
        }
    }

    override func mouseMoved(with event: NSEvent) {
        pointerViewPoint = convert(event.locationInWindow, from: nil)
        if interactionMode == .typing {
            postTypingCursorAnchorOffset = nil
            // The caret follows the mouse until the first character is typed,
            // then locks in place, matching ZoomIt.
            if !annotationController.isTypingLocked {
                let insertion = contentPoint(forViewPoint: pointerViewPoint)
                annotationController.setInsertionPoint(insertion)
            }
        } else if !isDrawingMode {
            updateLatestCursorLocationFromMouse()
        }
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        // Some devices/contexts deliver a right-click over this overlay as a
        // leftMouseDown carrying buttonNumber 1 (the secondary button) rather
        // than a rightMouseDown. Route the secondary button to the right-click
        // handler so it still exits drawing mode.
        if event.buttonNumber == 1 {
            rightMouseDown(with: event)
            return
        }
        pointerViewPoint = convert(event.locationInWindow, from: nil)

        if isSelectingRegion {
            guard !regionSelectionLocked else { return }
            regionAnchor = pointerViewPoint
            regionRect = .zero
            regionDictationKeyGate.beginSelection()
            needsDisplay = true
            return
        }

        if interactionMode == .typing {
            discardComposition()
            if annotationController.isTypingLocked {
                finishLockedTypingAtCaret(reason: "mouse down locked")
                needsDisplay = true
                return
            }
            annotationController.setInsertionPoint(contentPoint(for: event))
            needsDisplay = true
            return
        }

        guard isDrawingMode else {
            // In live zoom, clicking must not enter drawing mode; the user
            // explicitly enters it with the draw hotkey (Control+1/Control+2).
            if interactionMode == .liveZoom {
                return
            }
            // The first press only arms drawing mode and shows the pen cursor;
            // it does not begin a stroke.
            enterDrawingMode()
            needsDisplay = true
            return
        }

        let tool = gestureTool(for: event) ?? annotationController.currentTool
        let point = contentPoint(for: event)
        annotationController.setInsertionPoint(point)
        annotationController.begin(at: point, tool: tool)
        isStroking = true
        activeStrokeTool = tool
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        pointerViewPoint = convert(event.locationInWindow, from: nil)
        if isSelectingRegion {
            guard !regionSelectionLocked else { return }
            updateRegionRect(to: pointerViewPoint)
            regionDictationKeyGate.noteDrag()
            needsDisplay = true
            return
        }
        if isDrawingMode && isStroking {
            annotationController.update(at: contentPoint(for: event))
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if event.buttonNumber == 1 {
            rightMouseUp(with: event)
            return
        }
        pointerViewPoint = convert(event.locationInWindow, from: nil)
        if isSelectingRegion {
            guard !regionSelectionLocked else { return }
            regionDictationKeyGate.endDrag()
            finishRegionSnip()
            return
        }
        if isDrawingMode && isStroking {
            annotationController.end(at: contentPoint(for: event))
            isStroking = false
            activeStrokeTool = nil
        }
        needsDisplay = true
    }

    override func rightMouseDown(with event: NSEvent) {
        pointerViewPoint = convert(event.locationInWindow, from: nil)
        if interactionMode == .typing {
            discardComposition()
            if annotationController.isTypingLocked {
                finishLockedTypingAtCaret(reason: "right mouse locked")
            } else {
                // Caret mode with nothing typed yet: return to pan/zoom mode.
                commandSink(.toggleTyping(rightAligned: false))
            }
            needsDisplay = true
            return
        }

        if isDrawingMode {
            // Right click leaves drawing mode and returns to the current
            // overlay mode; it does not exit ZoomIt.
            leaveDrawingModeFromRightClick()
            return
        }
        // Right click no longer exits the overlay; use Esc or zoom out to 1x.
    }

    override func rightMouseUp(with event: NSEvent) {
        pointerViewPoint = convert(event.locationInWindow, from: nil)
        leaveDrawingModeFromRightClick()
    }

    override func otherMouseDown(with event: NSEvent) {
        pointerViewPoint = convert(event.locationInWindow, from: nil)
        leaveDrawingModeFromRightClick()
    }

    override func otherMouseUp(with event: NSEvent) {
        pointerViewPoint = convert(event.locationInWindow, from: nil)
        leaveDrawingModeFromRightClick()
    }

    override func scrollWheel(with event: NSEvent) {
        if interactionMode == .typing {
            if event.scrollingDeltaY > 0 {
                commandSink(.increaseFontSize)
            } else if event.scrollingDeltaY < 0 {
                commandSink(.decreaseFontSize)
            }
            needsDisplay = true
            return
        }

        if isDrawingMode {
            if event.scrollingDeltaY > 0 {
                commandSink(.increasePenWidth)
            } else if event.scrollingDeltaY < 0 {
                commandSink(.decreasePenWidth)
            }
            needsDisplay = true
            return
        }

        let delta = event.scrollingDeltaY
        guard delta != 0 else { return }

        // Use the same discrete steps as the Up/Down arrow keys (ZoomIt's
        // doubling/halving telescope steps) instead of a smooth zoom.
        if event.hasPreciseScrollingDeltas {
            // Trackpad / precise mouse: accumulate pixels into whole steps and
            // reset the accumulator whenever the scroll direction reverses.
            if (delta > 0) != (scrollZoomAccumulator > 0) {
                scrollZoomAccumulator = 0
            }
            scrollZoomAccumulator += delta
            let threshold: CGFloat = 40
            while scrollZoomAccumulator >= threshold {
                scrollZoomAccumulator -= threshold
                commandSink(.zoomIn)
            }
            while scrollZoomAccumulator <= -threshold {
                scrollZoomAccumulator += threshold
                commandSink(.zoomOutOrExit)
            }
        } else {
            // Classic wheel: one zoom step per notch.
            commandSink(delta > 0 ? .zoomIn : .zoomOutOrExit)
        }
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        if isSelectingRegion {
            if event.keyCode == 53 {
                cancelRegionSnip()
            } else {
                let dictationEnabled = settingsStore.load().snipDictationEnabled
                let isClipboardSnip: Bool
                if case .copyImage = regionAction {
                    isClipboardSnip = true
                } else {
                    isClipboardSnip = false
                }
                if regionDictationKeyGate.shouldStart(
                    keyCode: event.keyCode,
                    isRepeat: event.isARepeat,
                    isEnabled: dictationEnabled,
                    isClipboardSnip: isClipboardSnip
                ) {
                    startRegionDictation()
                }
            }
            return
        }
        // While an input method is composing (a Chinese IME's phonetic preedit,
        // for example) every key belongs to the IME — including Esc, Return,
        // Backspace and the arrows, which select candidates, page through them
        // or cancel the composition rather than acting on the annotation.
        if interactionMode == .typing && annotationController.hasMarkedText {
            inputContext?.handleEvent(event)
            needsDisplay = true
            return
        }
        // ⌘V pastes clipboard text into the annotation being typed, useful for
        // text an input method makes awkward to type on the overlay. Matched by
        // character rather than key code so it follows the keyboard layout.
        if interactionMode == .typing, event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "v" {
            pasteClipboardText()
            return
        }
        switch event.keyCode {
        case 53:
            // Esc leaves typing mode first (matching ZoomIt). In live-zoom
            // drawing it leaves drawing mode but stays in live zoom; otherwise
            // it exits the overlay.
            if interactionMode == .typing {
                commandSink(.toggleTyping(rightAligned: false))
            } else if interactionMode == .liveZoom && isDrawingMode {
                exitDrawingMode()
                needsDisplay = true
            } else {
                commandSink(.exit)
            }
        case 48:
            // Swallow Tab so it never beeps; the ellipse gesture reads the live
            // Tab key state at stroke start instead.
            break
        case 126:
            if interactionMode == .typing {
                commandSink(.increaseFontSize)
                needsDisplay = true
            } else {
                handleVerticalArrow(up: true, shift: event.modifierFlags.contains(.shift))
            }
        case 125:
            if interactionMode == .typing {
                commandSink(.decreaseFontSize)
                needsDisplay = true
            } else {
                handleVerticalArrow(up: false, shift: event.modifierFlags.contains(.shift))
            }
        case 6 where event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control):
            // ⌘Z (macOS convention) or Ctrl+Z (matching Windows ZoomIt) undoes the last gesture.
            commandSink(.undo)
        case 1 where event.modifierFlags.contains(.command):
            // ⌘S saves the whole zoomed viewport (matching ZoomIt's Ctrl+S).
            saveViewport()
        case 8 where event.modifierFlags.contains(.command):
            // ⌘C copies the whole zoomed viewport (matching ZoomIt's Ctrl+C).
            copyViewport()
        case 51 where interactionMode == .typing, 117 where interactionMode == .typing:
            annotationController.deleteBackward()
            needsDisplay = true
        case 36 where interactionMode == .typing, 76 where interactionMode == .typing:
            // Return / Enter starts a new line. The caret drops to the next line
            // left-aligned with the start of the text (right edge for
            // right-aligned typing), matching standard multi-line text entry.
            annotationController.insertText("\n")
            needsDisplay = true
        default:
            if interactionMode == .typing {
                // Route through the input context so input methods can compose;
                // plain keys come straight back through NSTextInputClient's
                // insertText, composing ones via setMarkedText.
                if inputContext?.handleEvent(event) != true,
                   Self.typesAsText(modifiers: event.modifierFlags),
                   let characters = event.characters, !characters.isEmpty {
                    annotationController.insertText(characters)
                }
                needsDisplay = true
            } else {
                handleDrawingShortcut(event) ?? interpretKeyEvents([event])
            }
        }
    }

    /// Commands an input method emits (move-left, cancel, …) have no meaning on
    /// an annotation canvas; swallowing them in typing mode avoids the beep.
    /// Other modes keep the standard responder behaviour.
    override func doCommand(by selector: Selector) {
        guard interactionMode == .typing else {
            super.doCommand(by: selector)
            return
        }
    }

    /// Whether an unhandled key event should be typed into the annotation.
    /// Command and Control mean the key is a shortcut, so an unrecognized one
    /// like ⌘A does nothing instead of typing "a", and Control combinations do
    /// not put their control character on screen. Option is left alone because
    /// it produces real characters.
    static func typesAsText(modifiers: NSEvent.ModifierFlags) -> Bool {
        !modifiers.contains(.command) && !modifiers.contains(.control)
    }

    private func pasteClipboardText() {
        guard let clipboard = NSPasteboard.general.string(forType: .string) else { return }
        let text = Self.normalizedPasteText(clipboard)
        guard !text.isEmpty else { return }
        annotationController.insertText(text)
        needsDisplay = true
    }

    /// Normalizes clipboard text for the annotation: Windows and classic Mac
    /// line endings become "\n" so the caret math in
    /// `AnnotationController.typingCaret()`, which counts "\n", agrees with what
    /// the text actually draws.
    static func normalizedPasteText(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private func handleDrawingShortcut(_ event: NSEvent) -> Void? {
        guard let key = event.charactersIgnoringModifiers?.lowercased() else { return nil }
        let shift = event.modifierFlags.contains(.shift)
        let control = event.modifierFlags.contains(.control)

        switch key {
        case "r": commandSink(shift ? .setHighlightColor(.red) : .setColor(.red))
        case "g": commandSink(shift ? .setHighlightColor(.green) : .setColor(.green))
        case "b": commandSink(shift ? .setHighlightColor(.blue) : .setColor(.blue))
        case "y": commandSink(shift ? .setHighlightColor(.yellow) : .setColor(.yellow))
        case "o": commandSink(shift ? .setHighlightColor(.orange) : .setColor(.orange))
        case "p": commandSink(shift ? .setHighlightColor(.pink) : .setColor(.pink))
        case "w":
            // Ctrl+W blanks the screen white as a sketch pad (matches the Draw
            // tab help); Shift+W selects the white highlighter; plain W selects
            // the white pen.
            switch Self.whiteBlackKeyAction(control: control, shift: shift, isDrawingMode: isDrawingMode) {
            case .blankScreen: toggleBlankScreen(.white)
            case .highlightColor: commandSink(.setHighlightColor(.white))
            case .penColor: commandSink(.setColor(.white))
            }
        case "k":
            switch Self.whiteBlackKeyAction(control: control, shift: shift, isDrawingMode: isDrawingMode) {
            case .blankScreen: toggleBlankScreen(.black)
            case .highlightColor: commandSink(.setHighlightColor(.black))
            case .penColor: commandSink(.setColor(.black))
            }
        case "f": commandSink(.setTool(.pen))
        case "l": commandSink(.setTool(.line))
        case "a": commandSink(.setTool(.arrow))
        case "e":
            // E erases all drawing, matching Windows ZoomIt.
            commandSink(.clear)
        case "h": commandSink(.setTool(.highlighter))
        case "t":
            // T enters typing mode left-justified; Shift+T right-justified.
            commandSink(.toggleTyping(rightAligned: event.modifierFlags.contains(.shift)))
        case "[": commandSink(.decreasePenWidth)
        case "]": commandSink(.increasePenWidth)
        default: return nil
        }

        needsDisplay = true
        return ()
    }

    private func toggleBlankScreen(_ screen: BlankScreen) {
        blankScreen = (blankScreen == screen) ? nil : screen
        needsDisplay = true
    }

    enum WhiteBlackKeyAction: Equatable { case blankScreen, highlightColor, penColor }

    /// Decides what the W/K keys do while drawing: Ctrl blanks the screen (white
    /// or black sketch pad), Shift selects the highlighter of that shade, and
    /// plain selects the solid pen colour.
    static func whiteBlackKeyAction(control: Bool, shift: Bool, isDrawingMode: Bool) -> WhiteBlackKeyAction {
        if control && isDrawingMode { return .blankScreen }
        if shift { return .highlightColor }
        return .penColor
    }

    private func drawTypingCaret(in context: CGContext, source: CGRect) {
        guard let caret = annotationController.typingCaret() else { return }
        let color = annotationController.currentStyle.color.nsColor
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(max(1, caret.height * 0.06))
        context.setLineCap(.butt)
        context.beginPath()
        context.move(to: caret.origin)
        context.addLine(to: CGPoint(x: caret.origin.x, y: caret.origin.y + caret.height))
        context.strokePath()
    }

    private func contentPoint(for event: NSEvent) -> CGPoint {
        let viewPoint = convert(event.locationInWindow, from: nil)
        return contentPoint(forViewPoint: viewPoint)
    }

    private func contentPoint(forViewPoint viewPoint: CGPoint) -> CGPoint {
        viewportController.contentPoint(for: viewPoint, destinationBounds: bounds, cursorLocation: latestCursorLocation)
    }

    /// Maps a held modifier (or Tab) at stroke start to a ZoomIt shape gesture:
    /// Ctrl = rectangle, Shift = line, Ctrl+Shift = arrow, Tab = ellipse.
    private func gestureTool(for event: NSEvent) -> AnnotationTool? {
        let modifiers = event.modifierFlags
        let shift = modifiers.contains(.shift)
        let control = modifiers.contains(.control)
        if control && shift { return .arrow }
        if control { return .rectangle }
        if shift { return .line }
        if tabKeyIsDown() { return .ellipse }
        return nil
    }

    private func tabKeyIsDown() -> Bool {
        // Query the live keyboard state so a missed key-up can never leave us
        // stuck in the ellipse gesture. 0x30 is the Tab virtual key code.
        CGEventSource.keyState(.combinedSessionState, key: 0x30)
    }

    private func handleVerticalArrow(up: Bool, shift: Bool) {
        if shift {
            commandSink(up ? .increasePenWidth : .decreasePenWidth)
        } else {
            commandSink(up ? .zoomIn : .zoomOutOrExit)
        }
        needsDisplay = true
    }

    private func enterDrawingMode() {
        guard !isDrawingMode else { return }
        isDrawingMode = true
        isStroking = false
        startDrawingRightClickMonitor()
        updateLiveZoomInteractivity()
    }

    private func exitDrawingMode(restoreCursor: Bool = true) {
        guard isDrawingMode else { return }
        isDrawingMode = false
        isStroking = false
        activeStrokeTool = nil
        blankScreen = nil
        stopDrawingRightClickMonitor()
        // Keep the zoom anchored where it was while drawing. The physical mouse
        // moved around the screen while drawing, so warp the (hidden) system
        // cursor back to the frozen anchor. This keeps panning continuous and
        // prevents the view from jumping when leaving drawing mode.
        if restoreCursor, let anchor = latestCursorLocation {
            warpCursor(toGlobal: anchor)
        }
        updateLiveZoomInteractivity()
    }

    private func leaveDrawingModeFromRightClick() {
        guard isDrawingMode else { return }
        if isStroking {
            annotationController.end(at: contentPoint(forViewPoint: pointerViewPoint))
        }
        exitDrawingMode()
        needsDisplay = true
    }

    private func startDrawingRightClickMonitor() {
        guard drawingRightClickMonitor == nil else { return }
        drawingRightClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp]) { [weak self] event in
            let windowNumber = event.window?.windowNumber
            let location = event.locationInWindow
            let handled = MainActor.assumeIsolated { () -> Bool in
                self?.handleDrawingRightClick(windowNumber: windowNumber, locationInWindow: location) ?? false
            }
            return handled ? nil : event
        }
        drawingGlobalRightClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp]) { [weak self] _ in
            MainActor.assumeIsolated {
                _ = self?.handleDrawingRightClick(windowNumber: nil, locationInWindow: nil)
            }
        }
    }

    private func handleDrawingRightClick(windowNumber: Int?, locationInWindow: CGPoint?) -> Bool {
        guard isDrawingMode else { return false }
        if let locationInWindow, windowNumber == window?.windowNumber {
            pointerViewPoint = convert(locationInWindow, from: nil)
        } else {
            syncPointerViewPointFromMouse()
        }
        leaveDrawingModeFromRightClick()
        return true
    }

    private func stopDrawingRightClickMonitor() {
        if let drawingRightClickMonitor {
            NSEvent.removeMonitor(drawingRightClickMonitor)
        }
        drawingRightClickMonitor = nil
        if let drawingGlobalRightClickMonitor {
            NSEvent.removeMonitor(drawingGlobalRightClickMonitor)
        }
        drawingGlobalRightClickMonitor = nil
    }

    /// When typing mode ends, keep the system cursor at the last mouse position
    /// tracked while typing, or at the text caret once text has locked it.
    private func anchorCursorAfterTyping() {
        if annotationController.isTypingLocked, let caret = annotationController.typingCaret() {
            anchorCursor(toContentPoint: caret.origin, reason: "anchor after typing caret")
            return
        }
        syncPointerViewPointFromMouse()
        latestCursorLocation = NSEvent.mouseLocation
    }

    /// Abandons any in-progress input method composition, both in the IME and
    /// in the annotation showing its preedit.
    private func discardComposition() {
        guard annotationController.hasMarkedText else { return }
        // Drop the preedit first: discardMarkedText makes the input method
        // finalize, and its unmarkText callback accepts whatever is still
        // marked. With the annotation already cleared there is nothing left for
        // it to accept, so an abandoned composition never lands on screen.
        annotationController.clearMarkedText()
        inputContext?.discardMarkedText()
    }

    private func finishLockedTypingAtCaret(reason: String) {
        let insertion = annotationController.typingCaret()?.origin ?? contentPoint(forViewPoint: pointerViewPoint)
        annotationController.setInsertionPoint(insertion)
        anchorCursor(toContentPoint: insertion, reason: reason)
    }

    private func anchorCursor(toContentPoint point: CGPoint, reason: String) {
        let source = viewportController.sourceRect(for: bounds, cursorLocation: latestCursorLocation)
        pointerViewPoint = viewPoint(forContentPoint: point, source: source)
        if let global = screenLocation(forViewPoint: pointerViewPoint) {
            warpCursor(toGlobal: global)
            if interactionMode == .drawOnly {
                latestCursorLocation = global
                postTypingCursorAnchorOffset = nil
            } else if let anchor = latestCursorLocation {
                postTypingCursorAnchorOffset = CGPoint(x: anchor.x - global.x, y: anchor.y - global.y)
            }
        }
    }

    private func updateLatestCursorLocationFromMouse() {
        let mouse = NSEvent.mouseLocation
        if let offset = postTypingCursorAnchorOffset {
            latestCursorLocation = CGPoint(x: mouse.x + offset.x, y: mouse.y + offset.y)
        } else {
            latestCursorLocation = mouse
        }
    }

    private func syncPointerViewPointFromMouse() {
        guard let window else { return }
        let windowPoint = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        pointerViewPoint = convert(windowPoint, from: nil)
    }

    private func warpCursor(toGlobal point: CGPoint) {
        guard let primaryHeight = NSScreen.screens.first?.frame.height else { return }
        // NSEvent.mouseLocation uses a bottom-left origin on the primary screen;
        // CGWarpMouseCursorPosition expects a top-left origin, so flip Y.
        CGWarpMouseCursorPosition(CGPoint(x: point.x, y: primaryHeight - point.y))
    }

    private func viewPoint(forContentPoint point: CGPoint, source: CGRect) -> CGPoint {
        CGPoint(
            x: ((point.x - source.minX) / source.width) * bounds.width,
            y: ((point.y - source.minY) / source.height) * bounds.height
        )
    }

    private func screenLocation(forViewPoint viewPoint: CGPoint) -> CGPoint? {
        guard let window else { return nil }
        let windowPoint = convert(viewPoint, to: nil)
        return window.convertPoint(toScreen: windowPoint)
    }

    private func hideSystemCursor() {
        guard !cursorHidden else { return }
        NSCursor.hide()
        cursorHidden = true
    }

    private func showSystemCursor() {
        guard cursorHidden else { return }
        NSCursor.unhide()
        cursorHidden = false
    }

    func prepareForClose() {
        if isSelectingRegion {
            cancelRegionSnip()
        }
        regionErrorDismissTask?.cancel()
        regionDictationSession?.cancel()
        regionDictationSession = nil
        popRegionCursor()
        stopLiveMouseTracking()
        stopDrawingRightClickMonitor()
        showSystemCursor()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Keep the system cursor hidden the whole time the overlay is on screen so
        // it is invisible while panning and drawing; the pen indicator is drawn
        // separately in drawing mode.
        if window != nil {
            hideSystemCursor()
            updateLiveZoomInteractivity()
        } else {
            stopLiveMouseTracking()
            stopDrawingRightClickMonitor()
            showSystemCursor()
        }
    }

    /// Live zoom is interactive (click-through, real cursor visible) whenever it
    /// is not in drawing mode, letting the user keep using the system while the
    /// magnified view follows the cursor. Drawing mode (and every other mode)
    /// captures input modally as usual.
    private var isInteractiveLiveZoom: Bool {
        interactionMode == .liveZoom && !isDrawingMode && !isSelectingRegion
    }

    private func updateLiveZoomInteractivity() {
        guard let window else { return }
        let interactive = isInteractiveLiveZoom
        guard interactive != liveZoomClickThrough else { return }
        liveZoomClickThrough = interactive
        if interactive {
            // Pass mouse events through to the apps underneath and show the real
            // cursor; a global monitor keeps the magnified view tracking it.
            window.ignoresMouseEvents = true
            showSystemCursor()
            startLiveMouseTracking()
        } else {
            // Reclaim input so the overlay can draw/pan modally.
            stopLiveMouseTracking()
            window.ignoresMouseEvents = false
            hideSystemCursor()
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(self)
        }
    }

    private func startLiveMouseTracking() {
        guard liveMouseMonitor == nil else { return }
        liveMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleGlobalMouseMove()
            }
        }
    }

    private func stopLiveMouseTracking() {
        if let liveMouseMonitor {
            NSEvent.removeMonitor(liveMouseMonitor)
        }
        liveMouseMonitor = nil
    }

    private func handleGlobalMouseMove() {
        // Follow the real cursor so the magnified region recenters on it. The
        // source-rect math anchors the point under the cursor to itself, so the
        // content beneath the cursor stays aligned for accurate clicks.
        latestCursorLocation = NSEvent.mouseLocation
        needsDisplay = true
    }

    /// Renders the current viewport (magnified image plus annotations) to a
    /// bitmap and copies it to the clipboard.
    private func copyViewport() {
        guard let image = captureViewportImage() else { return }
        ImageExporter.copyToPasteboard(image)
    }

    /// Renders the current viewport and presents a Save dialog to write it as
    /// PNG.
    private func saveViewport() {
        guard let image = captureViewportImage() else { return }
        presentSavePanelOverOverlay(image)
    }

    /// Presents a Save dialog above the overlay (whose `.screenSaver` level would
    /// otherwise hide it) with the cursor visible, then restores both. Honors the
    /// snip preferences: also copies to the clipboard when configured, and writes
    /// directly to the configured directory instead of showing a dialog.
    private func presentSavePanelOverOverlay(_ image: CGImage) {
        let settings = UserDefaultsSettingsStore().load()
        if settings.copySnipToClipboardOnSave {
            ImageExporter.copyToPasteboard(image)
        }
        if settings.saveSnipToDirectory {
            if ImageExporter.writeToDirectory(
                image,
                directoryPath: settings.snipSaveDirectory,
                userSelectedResourceAccess: userSelectedResourceAccess
            ) {
                return
            }
        }
        let savedLevel = window?.level
        let wasCursorHidden = cursorHidden
        window?.level = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)
        if wasCursorHidden { showSystemCursor() }
        ImageExporter.presentSavePanel(for: image)
        if let savedLevel { window?.level = savedLevel }
        if wasCursorHidden { hideSystemCursor() }
    }

    /// Snapshots exactly what the overlay is displaying (magnified image plus
    /// annotations) at the view's backing resolution.
    private func captureViewportImage() -> CGImage? {
        guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        cacheDisplay(in: bounds, to: rep)
        return rep.cgImage
    }

    /// Snapshots the visible overlay for the recorder. `sourceRect` is a region
    /// recording crop in display points with a top-left origin.
    func captureRecordingImage(sourceRect: CGRect?) -> CGImage? {
        displayIfNeeded()
        guard let image = captureViewportImage() else { return nil }
        guard let sourceRect else { return image }

        let scale = window?.backingScaleFactor ?? capturedFrame.display.scaleFactor
        let pixelRect = CGRect(
            x: sourceRect.minX * scale,
            y: sourceRect.minY * scale,
            width: sourceRect.width * scale,
            height: sourceRect.height * scale
        ).integral
        return image.cropping(to: pixelRect)
    }

    // MARK: - Region snip

    /// Begins selecting a rectangle of the current viewport to copy or save.
    func beginRegionSnip(action: SnipAction, onFinished: @escaping () -> Void) {
        regionErrorDismissTask?.cancel()
        regionErrorDismissTask = nil
        regionDictationSession?.cancel()
        regionDictationSession = nil
        regionPendingDictationImage = nil
        regionDictationBadge = nil
        regionSelectionLocked = false
        regionDictationKeyGate.beginSelection()
        regionDictationGeneration += 1
        regionAction = action
        onRegionSnipFinished = onFinished
        regionAnchor = nil
        regionRect = .zero
        isSelectingRegion = true
        // In live zoom this drops click-through so the canvas captures the drag.
        if interactionMode == .liveZoom {
            updateLiveZoomInteractivity()
        }
        showSystemCursor()
        pushRegionCursor()
        needsDisplay = true
    }

    private func updateRegionRect(to point: CGPoint) {
        guard let anchor = regionAnchor else { return }
        regionRect = CGRect(
            x: min(anchor.x, point.x),
            y: min(anchor.y, point.y),
            width: abs(point.x - anchor.x),
            height: abs(point.y - anchor.y)
        )
    }

    private func finishRegionSnip() {
        let rect = regionRect
        let action = regionAction
        guard !regionSelectionLocked else { return }
        regionDictationKeyGate.endDrag()

        guard rect.width >= 3, rect.height >= 3 else {
            cancelRegionSnip()
            return
        }

        // Capture without the dimming/border UI, then restore it if dictation
        // must remain visible while Speech Recognition finalizes.
        isSelectingRegion = false
        needsDisplay = true
        displayIfNeeded()
        guard let full = captureViewportImage() else {
            endRegionSnip()
            return
        }
        let scale = window?.backingScaleFactor ?? capturedFrame.display.scaleFactor
        let pixelRect = CGRect(
            x: rect.minX * scale,
            y: rect.minY * scale,
            width: rect.width * scale,
            height: rect.height * scale
        ).integral
        guard let cropped = full.cropping(to: pixelRect) else {
            endRegionSnip()
            return
        }

        if case .copyImage = action, let regionDictationSession {
            isSelectingRegion = true
            regionSelectionLocked = true
            regionAnchor = nil
            regionPendingDictationImage = cropped
            popRegionCursor()
            needsDisplay = true
            regionDictationSession.stopAndFinalize { [weak self] result in
                self?.completeRegionDictation(result)
            }
            return
        }

        regionRect = .zero
        regionAnchor = nil
        popRegionCursor()
        switch action {
        case .saveImage:
            presentSavePanelOverOverlay(cropped)
        case .copyImage:
            ImageExporter.copyToPasteboard(cropped)
        case .recognizeText:
            OcrService.recognizeAndCopy(cropped)
        }
        endRegionSnip()
    }

    private func cancelRegionSnip() {
        regionDictationGeneration += 1
        regionErrorDismissTask?.cancel()
        regionErrorDismissTask = nil
        regionDictationSession?.cancel()
        regionDictationSession = nil
        regionPendingDictationImage = nil
        regionDictationBadge = nil
        regionSelectionLocked = false
        isSelectingRegion = false
        regionRect = .zero
        regionAnchor = nil
        popRegionCursor()
        endRegionSnip()
    }

    private func endRegionSnip() {
        regionErrorDismissTask?.cancel()
        regionErrorDismissTask = nil
        regionDictationSession?.cancel()
        regionDictationSession = nil
        regionPendingDictationImage = nil
        regionDictationBadge = nil
        regionSelectionLocked = false
        isSelectingRegion = false
        regionRect = .zero
        regionAnchor = nil
        popRegionCursor()
        needsDisplay = true
        if interactionMode == .liveZoom {
            updateLiveZoomInteractivity()
        } else {
            hideSystemCursor()
        }
        let callback = onRegionSnipFinished
        onRegionSnipFinished = nil
        callback?()
    }

    private func startRegionDictation() {
        guard regionDictationSession == nil else { return }
        let session = SnipDictationSession(permissionService: permissionService)
        session.onBadgeChange = { [weak self] badge in
            self?.regionDictationBadge = badge
            self?.needsDisplay = true
        }
        regionDictationSession = session
        session.start(deviceID: settingsStore.load().microphoneDeviceID)
    }

    private func completeRegionDictation(_ result: Result<String, SnipDictationFailure>) {
        guard let image = regionPendingDictationImage else { return }
        switch result {
        case .success(let transcript):
            let normalized = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            ImageExporter.copyToPasteboard(image, transcript: normalized)
            endRegionSnip()
        case .failure(let failure):
            regionDictationBadge = .error(failure.message)
            needsDisplay = true
            let generation = regionDictationGeneration
            regionErrorDismissTask?.cancel()
            regionErrorDismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self, self.regionDictationGeneration == generation else { return }
                self.endRegionSnip()
            }
        }
    }

    private func pushRegionCursor() {
        guard regionCursorLease == nil, let window else { return }
        let cursorLease = CrosshairCursorLease(window: window)
        cursorLease.activate()
        regionCursorLease = cursorLease
    }

    private func popRegionCursor() {
        regionCursorLease?.invalidate()
        regionCursorLease = nil
    }

    private func drawRegionSelection(in context: CGContext) {
        let dim = NSColor(white: 0, alpha: 0.45).cgColor
        context.setFillColor(dim)
        guard regionRect.width > 0, regionRect.height > 0 else {
            context.fill(bounds)
            return
        }
        // Dim everything except the selected region (four surrounding rects).
        let b = bounds
        context.fill(CGRect(x: 0, y: 0, width: b.width, height: regionRect.minY))
        context.fill(CGRect(x: 0, y: regionRect.maxY, width: b.width, height: b.height - regionRect.maxY))
        context.fill(CGRect(x: 0, y: regionRect.minY, width: regionRect.minX, height: regionRect.height))
        context.fill(CGRect(x: regionRect.maxX, y: regionRect.minY, width: b.width - regionRect.maxX, height: regionRect.height))

        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(1)
        context.stroke(regionRect.insetBy(dx: 0.5, dy: 0.5))

        if let regionDictationBadge {
            SnipDictationBadgeLayout.draw(regionDictationBadge, selection: regionRect, in: bounds)
        }
    }

    private func drawCursorIndicator(in context: CGContext, source: CGRect) {
        let zoomScale = source.width > 0 ? bounds.width / source.width : 1
        let radius = max(4, annotationController.currentStyle.rootWidth * zoomScale / 2)
        let center = pointerViewPoint
        let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)

        context.saveGState()
        context.setFillColor(annotationController.currentStyle.color.nsColor.cgColor)
        context.fillEllipse(in: rect)
        context.restoreGState()
    }
}
/// Text input plumbing so input methods that compose (Chinese, Japanese,
/// Korean, dead keys) work in typing mode. Without it the raw keystrokes —
/// bopomofo symbols, for instance — would be painted on screen instead of the
/// characters the IME produces.
///
/// Every callback is ignored outside typing mode: `interpretKeyEvents` is still
/// used as the fallback for unhandled keys in zoom/draw modes, and conforming to
/// this protocol makes it route those keys here.
extension ZoomCanvasView: @MainActor NSTextInputClient {
    /// `replacementRange` is deliberately ignored, here and in `setMarkedText`.
    /// Typing appends, so the composition is always the tail of the text and a
    /// concrete range naming that composition produces the same result as
    /// replacing the tail. A range naming already committed text would not, but
    /// reaching one means reconverting, and this view advertises no addressable
    /// document to reconvert from: `attributedSubstring` returns nil and
    /// `characterIndex(for:)` returns NSNotFound. Honouring arbitrary ranges
    /// would put the preedit in the middle of the text, which needs a real
    /// insertion point and selection model rather than an annotation that grows
    /// at the end.
    func insertText(_ string: Any, replacementRange: NSRange) {
        guard interactionMode == .typing else { return }
        annotationController.confirmMarkedText(Self.plainString(string))
        needsDisplay = true
    }

    /// The input method's selection within the composition is not tracked
    /// either: `selectedRange()` reports the caret at the end of the text.
    /// Showing an active clause would mean styling the preedit, which the
    /// annotation render path does not do.
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard interactionMode == .typing else { return }
        annotationController.setMarkedText(Self.plainString(string))
        needsDisplay = true
    }

    /// An input method finalizing a composition expects the marked text to stay
    /// as ordinary text, so this only ends the composition. Cancelling goes
    /// through setMarkedText("") or discardComposition() instead, which do
    /// remove it.
    func unmarkText() {
        guard interactionMode == .typing else { return }
        annotationController.acceptMarkedText()
        needsDisplay = true
    }

    func hasMarkedText() -> Bool {
        interactionMode == .typing && annotationController.hasMarkedText
    }

    /// Both ranges are measured from the start of the text being typed, the way
    /// NSTextInputClient defines them, and in UTF-16 units rather than
    /// Characters so a composition containing a non-BMP character reports the
    /// length the input method expects.
    func markedRange() -> NSRange {
        guard interactionMode == .typing else { return NSRange(location: NSNotFound, length: 0) }
        let length = annotationController.markedText.utf16.count
        guard length > 0 else { return NSRange(location: NSNotFound, length: 0) }
        // The composition is always the tail of the text being typed.
        let total = annotationController.typingText.utf16.count
        return NSRange(location: max(0, total - length), length: length)
    }

    /// Typing always appends, so the caret sits at the end of the text. Leaving
    /// typing mode does not clear the annotation being typed, so without the
    /// guard this would keep advertising an editable selection to the text
    /// input system in zoom and draw modes.
    func selectedRange() -> NSRange {
        guard interactionMode == .typing else { return NSRange(location: NSNotFound, length: 0) }
        return NSRange(location: annotationController.typingText.utf16.count, length: 0)
    }

    /// Positions the input method's candidate window at the text caret.
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard interactionMode == .typing, let window,
              let caret = annotationController.typingCaret() else {
            actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
            return .zero
        }
        // The rectangle covers the caret, which sits at the end of the text.
        actualRange?.pointee = NSRange(location: annotationController.typingText.utf16.count, length: 0)
        let source = viewportController.sourceRect(for: bounds, cursorLocation: latestCursorLocation)
        let top = viewPoint(forContentPoint: caret.origin, source: source)
        let bottom = viewPoint(forContentPoint: CGPoint(x: caret.origin.x, y: caret.origin.y + caret.height), source: source)
        let rect = NSRect(
            x: top.x,
            y: min(top.y, bottom.y),
            width: 1,
            height: max(1, abs(bottom.y - top.y))
        )
        return window.convertToScreen(convert(rect, to: nil))
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        nil
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        []
    }

    /// The canvas has no hit-testable text layout, so no point maps to a
    /// character index. NSNotFound is the documented answer for that; returning
    /// 0 would tell the input method every point is the start of the text.
    func characterIndex(for point: NSPoint) -> Int {
        NSNotFound
    }

    /// Input methods hand text over as either a plain or an attributed string;
    /// the annotation only carries characters, so the styling is dropped.
    private static func plainString(_ string: Any) -> String {
        (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
    }
}
