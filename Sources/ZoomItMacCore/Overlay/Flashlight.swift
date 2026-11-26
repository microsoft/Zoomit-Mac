import CoreGraphics
import Foundation

/// The flashlight effect from tsoding/boomer (MIT): everything outside a circle
/// around the pointer is dimmed. Toggling fades the shadow in or out, and radius
/// changes glide to a stop.
struct Flashlight {
    static let maxShadow: CGFloat = 0.8
    static let fadeRate: CGFloat = 6
    static let defaultRadius: CGFloat = 100
    static let radiusRange: ClosedRange<CGFloat> = 10...2000
    /// Velocity added per scroll notch. With the deceleration below, one notch
    /// changes the radius by `radiusImpulse / radiusDeceleration` points.
    static let radiusImpulse: CGFloat = 125
    static let radiusDeceleration: CGFloat = 10

    private(set) var isEnabled = false
    private(set) var shadow: CGFloat = 0
    /// In content (unzoomed) points, so the circle grows with the magnification.
    private(set) var radius = Flashlight.defaultRadius
    private var radiusVelocity: CGFloat = 0

    var isVisible: Bool { shadow > 0 }

    var isAnimating: Bool {
        shadow != (isEnabled ? Self.maxShadow : 0) || radiusVelocity != 0
    }

    mutating func toggle() {
        isEnabled.toggle()
    }

    /// Positive `notches` widen the circle, negative ones narrow it.
    mutating func changeRadius(notches: CGFloat) {
        guard isEnabled else { return }
        radiusVelocity += notches * Self.radiusImpulse
    }

    mutating func advance(by elapsed: TimeInterval) {
        let dt = CGFloat(max(0, elapsed))

        let fade = Self.fadeRate * dt
        shadow = isEnabled ? min(shadow + fade, Self.maxShadow) : max(shadow - fade, 0)

        guard radiusVelocity != 0 else { return }
        // Integrate the exponential decay exactly so the distance travelled does
        // not depend on the frame rate.
        let decay = exp(-Self.radiusDeceleration * dt)
        var next = radius + radiusVelocity * (1 - decay) / Self.radiusDeceleration
        radiusVelocity *= decay
        if abs(radiusVelocity) <= 1 {
            // Apply the remaining glide so stopping early loses no distance.
            next += radiusVelocity / Self.radiusDeceleration
            radiusVelocity = 0
        }
        radius = min(max(next, Self.radiusRange.lowerBound), Self.radiusRange.upperBound)
        if radius != next {
            radiusVelocity = 0
        }
    }

    func draw(in context: CGContext, bounds: CGRect, center: CGPoint, zoomScale: CGFloat) {
        guard isVisible else { return }
        let screenRadius = radius * zoomScale
        context.saveGState()
        context.setFillColor(CGColor(gray: 0, alpha: shadow))
        context.addRect(bounds)
        context.addEllipse(in: CGRect(
            x: center.x - screenRadius,
            y: center.y - screenRadius,
            width: screenRadius * 2,
            height: screenRadius * 2
        ))
        // Even-odd filling leaves the circle as a hole in the shadow.
        context.fillPath(using: .evenOdd)
        context.restoreGState()
    }
}
