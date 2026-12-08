import AppKit

@MainActor
final class AnnotationController {
    var currentTool: AnnotationTool = .pen
    var currentStyle: AnnotationStyle = .default

    // Typing mode state, mirroring ZoomIt's font scaling and justification.
    static let defaultFontSize: CGFloat = 20
    var typingFontSize: CGFloat = AnnotationController.defaultFontSize
    var typingRightAligned: Bool = false
    /// PostScript/font family name used for typing mode. Empty means the
    /// system font, matching the default appearance.
    var typingFontName: String = ""

    private var annotations: [Annotation] = []
    private var inProgress: Annotation?
    private var textAnnotationIndex: Int?
    private var insertionPoint: CGPoint = CGPoint(x: 120, y: 120)

    var annotationSnapshot: [Annotation] {
        annotations
    }

    var inProgressSnapshot: Annotation? {
        inProgress
    }

    /// Builds the typing-mode font for the given name and size, falling back to
    /// the semibold system font when no custom font is configured or available.
    static func typingFont(named name: String, size: CGFloat) -> NSFont {
        if !name.isEmpty, let font = NSFont(name: name, size: size) {
            return font
        }
        return NSFont.systemFont(ofSize: size, weight: .regular)
    }

    func reset() {
        annotations.removeAll()
        inProgress = nil
        textAnnotationIndex = nil
        insertionPoint = CGPoint(x: 120, y: 120)
        currentTool = .pen
        currentStyle = .default
        typingFontSize = AnnotationController.defaultFontSize
        typingRightAligned = false
    }

    func setInsertionPoint(_ point: CGPoint) {
        insertionPoint = point
        textAnnotationIndex = nil
    }

    /// Starts a fresh typing session, matching ZoomIt's behaviour when entering
    /// type mode (T enters left-justified, Shift+T right-justified).
    func beginTypingSession(rightAligned: Bool) {
        typingRightAligned = rightAligned
        textAnnotationIndex = nil
    }

    func increaseFontSize() {
        setTypingFontSize(typingFontSize * 1.1)
    }

    func decreaseFontSize() {
        setTypingFontSize(typingFontSize / 1.1)
    }

    private func setTypingFontSize(_ size: CGFloat) {
        typingFontSize = min(max(size, 10), 600)
        // Live-resize the text currently being typed, like ZoomIt.
        if let textAnnotationIndex, annotations.indices.contains(textAnnotationIndex),
           annotations[textAnnotationIndex].tool == .text {
            annotations[textAnnotationIndex].fontSize = typingFontSize
        }
    }

    /// Whether the typing caret is locked in place. ZoomIt lets the caret
    /// follow the mouse until the first character is typed, then locks it.
    var isTypingLocked: Bool {
        if let textAnnotationIndex, annotations.indices.contains(textAnnotationIndex),
           annotations[textAnnotationIndex].tool == .text {
            return true
        }
        return false
    }

    /// Returns the caret origin (top) and height in content space for the text
    /// currently being typed, or the insertion point when no text exists yet.
    func typingCaret() -> (origin: CGPoint, height: CGFloat)? {
        let activeAnnotation: Annotation?
        if let textAnnotationIndex, annotations.indices.contains(textAnnotationIndex),
           annotations[textAnnotationIndex].tool == .text {
            activeAnnotation = annotations[textAnnotationIndex]
        } else {
            activeAnnotation = nil
        }

        let fontSize = activeAnnotation?.fontSize ?? typingFontSize
        let fontName = activeAnnotation?.fontName ?? typingFontName
        let font = Self.typingFont(named: fontName, size: fontSize)
        let lineHeight = font.ascender - font.descender + font.leading

        guard let annotation = activeAnnotation, let point = annotation.points.first else {
            return (insertionPoint, lineHeight)
        }

        let lines = annotation.text.components(separatedBy: "\n")
        let lastLine = lines.last ?? ""
        let lastWidth = NSString(string: lastLine).size(withAttributes: [.font: font]).width
        let y = point.y + CGFloat(lines.count - 1) * lineHeight
        // Right-justified text grows to the left, so the caret stays at the
        // insertion point's x; left-justified text trails the last line.
        let x = annotation.rightAligned ? point.x : point.x + lastWidth
        return (CGPoint(x: x, y: y), lineHeight)
    }

    func begin(at point: CGPoint) {
        inProgress = Annotation(tool: currentTool, points: [point], style: currentStyle)
    }

    func begin(at point: CGPoint, tool: AnnotationTool) {
        inProgress = Annotation(tool: tool, points: [point], style: currentStyle)
    }

    func update(at point: CGPoint) {
        guard let tool = inProgress?.tool else { return }

        if tool == .pen || tool == .highlighter {
            inProgress?.points.append(point)
        } else if inProgress?.points.count == 1 {
            inProgress?.points.append(point)
        } else {
            inProgress?.points[1] = point
        }
    }

    func end(at point: CGPoint) {
        update(at: point)
        guard let annotation = inProgress else { return }
        annotations.append(annotation)
        inProgress = nil
    }

    func undo() {
        _ = annotations.popLast()
        textAnnotationIndex = nil
    }

    func clear() {
        annotations.removeAll()
        inProgress = nil
        textAnnotationIndex = nil
    }

    func insertText(_ text: String) {
        if let textAnnotationIndex, annotations.indices.contains(textAnnotationIndex), annotations[textAnnotationIndex].tool == .text {
            annotations[textAnnotationIndex].text.append(contentsOf: text)
            return
        }

        let annotation = Annotation(tool: .text, points: [insertionPoint], style: currentStyle, text: text, fontSize: typingFontSize, fontName: typingFontName, rightAligned: typingRightAligned)
        annotations.append(annotation)
        textAnnotationIndex = annotations.indices.last
    }

    func deleteBackward() {
        guard let textAnnotationIndex, annotations.indices.contains(textAnnotationIndex), annotations[textAnnotationIndex].tool == .text else {
            undo()
            return
        }

        if annotations[textAnnotationIndex].text.isEmpty {
            annotations.remove(at: textAnnotationIndex)
            self.textAnnotationIndex = nil
        } else {
            annotations[textAnnotationIndex].text.removeLast()
        }
    }

    /// A highlight is the translucent highlighter tool or any shape drawn with
    /// the translucent Shift+color style. Text is never treated as a highlight.
    private func isHighlight(_ annotation: Annotation) -> Bool {
        guard annotation.tool != .text else { return false }
        return annotation.tool == .highlighter || annotation.style.alpha < 1
    }

    func render(in context: CGContext, bounds: CGRect) {
        let all = annotations + Array(inProgress.map { [$0] } ?? [])
        let highlights = all.filter(isHighlight)
        let solids = all.filter { !isHighlight($0) }

        // Composite every highlight into a single transparency layer drawn at
        // full opacity, then blend the whole layer once at the highlight alpha.
        // This way overlapping highlight strokes (within or across annotations)
        // paint the same opaque pixels and never accumulate, so going over a
        // highlight again doesn't darken it. Highlights sit beneath solid ink.
        if !highlights.isEmpty {
            context.saveGState()
            context.setAlpha(AnnotationStyle.highlightAlpha)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            for annotation in highlights {
                render(annotation, in: context, forceOpaque: true)
            }
            context.endTransparencyLayer()
            context.restoreGState()
        }

        for annotation in solids {
            render(annotation, in: context)
        }
    }

    private func render(_ annotation: Annotation, in context: CGContext, forceOpaque: Bool = false) {
        guard let first = annotation.points.first else { return }

        let highlight = isHighlight(annotation)
        // Inside the highlight transparency layer everything is drawn opaque so
        // overlaps don't accumulate; the layer applies the highlight alpha once.
        let drawAlpha: CGFloat = forceOpaque ? 1 : (highlight ? AnnotationStyle.highlightAlpha : annotation.style.alpha)
        let color = annotation.style.color.nsColor.withAlphaComponent(drawAlpha)
        context.setStrokeColor(color.cgColor)
        context.setFillColor(color.cgColor)
        context.setLineWidth(annotation.style.rootWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        switch annotation.tool {
        case .pen, .highlighter:
            let path = CGMutablePath()
            path.move(to: first)
            for point in annotation.points.dropFirst() {
                path.addLine(to: point)
            }
            context.addPath(path)
            context.strokePath()
        case .line, .arrow:
            guard let last = annotation.points.last else { return }
            // Only draw the arrowhead once the shaft is long enough to make the
            // direction unambiguous; until then show a plain line without a tip.
            let shaftLength = hypot(last.x - first.x, last.y - first.y)
            let headLength = annotation.style.rootWidth * 3.5
            if annotation.tool == .arrow && annotation.points.count >= 2 && shaftLength >= headLength {
                // ZoomIt anchors the arrowhead at the start point (where the
                // drag began) and trails the shaft out to the current cursor.
                drawArrow(tail: last, tip: first, width: annotation.style.rootWidth, color: color, in: context)
            } else {
                context.move(to: first)
                context.addLine(to: last)
                context.strokePath()
            }
        case .rectangle:
            guard let last = annotation.points.last else { return }
            let rect = CGRect(origin: first, size: CGSize(width: last.x - first.x, height: last.y - first.y)).standardized
            // In highlight mode shapes are filled so they read as a highlight
            // swatch; otherwise they're outlined.
            if highlight {
                context.fill(rect)
            } else {
                context.stroke(rect)
            }
        case .ellipse:
            guard let last = annotation.points.last else { return }
            let rect = CGRect(origin: first, size: CGSize(width: last.x - first.x, height: last.y - first.y)).standardized
            if highlight {
                context.fillEllipse(in: rect)
            } else {
                context.strokeEllipse(in: rect)
            }
        case .text:
            drawText(annotation)
        }
    }

    private func drawText(_ annotation: Annotation) {
        guard let point = annotation.points.first else { return }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = annotation.rightAligned ? .right : .left
        let attributes: [NSAttributedString.Key: Any] = [
            .font: Self.typingFont(named: annotation.fontName, size: annotation.fontSize),
            .foregroundColor: annotation.style.color.nsColor.withAlphaComponent(annotation.style.alpha),
            .paragraphStyle: paragraph
        ]
        let string = NSString(string: annotation.text)
        if annotation.rightAligned {
            // Anchor the right edge of the text at the insertion point so the
            // text grows to the left as ZoomIt's right-justified mode does.
            let size = string.size(withAttributes: attributes)
            let rect = CGRect(x: point.x - size.width, y: point.y, width: size.width, height: size.height)
            string.draw(in: rect, withAttributes: attributes)
        } else {
            string.draw(at: point, withAttributes: attributes)
        }
    }

    private func drawArrow(tail: CGPoint, tip: CGPoint, width: CGFloat, color: NSColor, in context: CGContext) {
        let dx = tip.x - tail.x
        let dy = tip.y - tail.y
        let length = hypot(dx, dy)
        let ux: CGFloat = length > 0 ? dx / length : 1
        let uy: CGFloat = length > 0 ? dy / length : 0

        // Match Windows ZoomIt's DrawArrow geometry and full-width rounded stroke.
        let headLength = width * 2.5
        let headHalfWidth = width * 1.5
        let neckLength = headLength / 2

        func point(back: CGFloat, side: CGFloat = 0) -> CGPoint {
            CGPoint(x: tip.x - ux * back - uy * side, y: tip.y - uy * back + ux * side)
        }

        context.setStrokeColor(color.cgColor)
        // Keep the shaft's native line rasterization while matching the Windows head.
        context.move(to: tail)
        context.addLine(to: point(back: neckLength))
        context.strokePath()

        context.move(to: tip)
        context.addLine(to: point(back: neckLength))
        context.addLine(to: point(back: headLength, side: headHalfWidth))
        context.addLine(to: tip)
        context.addLine(to: point(back: headLength, side: -headHalfWidth))
        context.addLine(to: point(back: neckLength))
        context.strokePath()
    }
}