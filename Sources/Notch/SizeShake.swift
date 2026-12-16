import SwiftUI

/// One short, damped "no": the size was saved, but the camera housing decides
/// how big the notch is drawn here. Shared by the notch and its Size setting
/// so both say it the same way.
///
/// Keyframes restart cleanly when asked again mid-shake. Only the drawing
/// moves, so neither a form row nor the notch's hit regions are laid out again.
struct SizeShake: ViewModifier {
    static let duration: TimeInterval = 0.35
    /// The turning points of three oscillations whose travel dies away.
    static let turns: [CGFloat] = [3.67, -3, 2.33, -1.67, 1, -0.33]

    let trigger: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.keyframeAnimator(initialValue: CGFloat(0), trigger: reduceMotion ? 0 : trigger) { view, x in
            view.offset(x: x)
        } keyframes: { _ in
            let beat = Self.duration / Double(Self.turns.count)
            CubicKeyframe(Self.turns[0], duration: beat / 2)
            CubicKeyframe(Self.turns[1], duration: beat)
            CubicKeyframe(Self.turns[2], duration: beat)
            CubicKeyframe(Self.turns[3], duration: beat)
            CubicKeyframe(Self.turns[4], duration: beat)
            CubicKeyframe(Self.turns[5], duration: beat)
            CubicKeyframe(0, duration: beat / 2)
        }
    }
}
