import SwiftUI

/// Every number in this app's UI is measured off the Figma frame in
/// `docs/design/frame-124-hover-tooltip.png` (2000 x 2000 px), so the layout is
/// *proportionally* exact rather than eyeballed.
///
/// The frame fixes only ratios, never an absolute size, so one anchor picks the
/// scale: the design spec calls the provider ring 44pt across, and it measures
/// 117px in the frame. Change `scale` and the whole surface — notch, rings,
/// type, tooltip — resizes together, still in the design's proportions.
enum Design {
    /// Points per pixel of the design frame.
    static let scale: CGFloat = 44.0 / 117.0

    /// A distance measured in design-frame pixels, in points.
    static func px(_ pixels: CGFloat) -> CGFloat { pixels * scale }

    /// `points` rounded to whole device pixels, at least one. For a stroke
    /// whose position moves: the renderer snaps each of its edges to the
    /// pixel grid, so a width between two pixel counts draws as one count or
    /// the other depending on where it lands, and a moving mark grows and
    /// shrinks as it moves. A whole number of pixels draws the same anywhere.
    static func devicePixels(_ points: CGFloat, scale displayScale: CGFloat) -> CGFloat {
        guard displayScale > 0 else { return points }
        return max((points * displayScale).rounded(), 1) / displayScale
    }

    /// Cap-height fraction of an em for SF Pro. Text in the frame can only be
    /// measured by its cap height, so this converts back to a point size.
    private static let capRatio: CGFloat = 0.714

    /// The point size whose capital letters are `pixels` tall in the frame.
    static func fontSize(capPixels pixels: CGFloat) -> CGFloat {
        px(pixels) / capRatio
    }
}
