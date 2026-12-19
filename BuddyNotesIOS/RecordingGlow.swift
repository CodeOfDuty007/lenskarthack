#if os(iOS)
import SwiftUI
import UIKit

/// Add once as an overlay on the full recording scene, including its safe areas.
/// The microphone drives luminance alone. Silence keeps a quiet, steady rim.
@MainActor
struct RecordingGlow: View {
    let level: Float
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDimFlashingLights) private var dimFlashes
    @StateObject private var rim = Rim()

    var body: some View {
        let still = reduceMotion || dimFlashes || Self.savingEnergy
        let brightness = still ? 0.30 : Self.brightness(level)
        GeometryReader { bounds in
            let tile = rim.tile(for: Self.corners(in: bounds))
            Image(uiImage: tile.image)
                .renderingMode(.original)
                .resizable(capInsets: tile.caps, resizingMode: .stretch)
                .interpolation(.high)
                .frame(width: bounds.size.width, height: bounds.size.height)
                .opacity(brightness)
                .animation(still ? nil : .easeInOut(duration: 0.48), value: brightness)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The full-screen effect stays visible but static while saving power.
    static var savingEnergy: Bool {
        let process = ProcessInfo.processInfo
        return process.isLowPowerModeEnabled || process.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    /// Compress isolated peaks and ignore a low microphone noise floor.
    private static func brightness(_ level: Float) -> Double {
        guard level.isFinite else { return 0.24 }
        let peak = max(0, min(1, Double(level)) - 0.008)
        return 0.24 + 0.25 * peak / (peak + 0.14)
    }

    private static func corners(in bounds: GeometryProxy) -> RectangleCornerRadii {
        if #available(iOS 27.0, *), let radii = bounds.concentricCornerRadii {
            return radii
        }
        // Some hosts do not publish their window shape. Use a proportional
        // fallback for those full-screen phone presentations only.
        let r = min(65, min(bounds.size.width, bounds.size.height) * 0.15)
        return RectangleCornerRadii(topLeading: r, bottomLeading: r, bottomTrailing: r, topTrailing: r)
    }

    /// One small, stretchable texture per window shape. Corners stay at their
    /// natural dimensions. Only the transparent center and straight edges
    /// stretch. No display timer, per-frame blur or full-screen offscreen pass.
    @MainActor
    private final class Rim: ObservableObject {
        struct Tile {
            let image: UIImage
            let caps: EdgeInsets
        }
        private var cached: (corners: RectangleCornerRadii, tile: Tile)?

        func tile(for corners: RectangleCornerRadii) -> Tile {
            if let cached, cached.corners == corners { return cached.tile }
            let radius = max(corners.topLeading, corners.bottomLeading,
                             corners.topTrailing, corners.bottomTrailing)
            // Continuous curves run beyond their nominal tangent radius.
            let cap = ceil(max(44, radius * 1.65 + 2))
            let size = CGSize(width: 2 * cap + 6, height: 2 * cap + 6)
            let path = Path(roundedRect: CGRect(origin: .zero, size: size),
                            cornerRadii: corners, style: .continuous).cgPath
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = false
            format.preferredRange = .standard
            let image = UIGraphicsImageRenderer(size: size, format: format).image { renderer in
                let context = renderer.cgContext
                context.addPath(path)
                context.clip()
                context.setLineJoin(.round)
                var accumulated = 0.0
                for distance in stride(from: 40, through: 1, by: -1) {
                    let d = Double(distance) - 0.5
                    // A close white reflection over a wide, softer penumbra.
                    let a = 0.30 * exp(-d / 2.0) + 0.18 * exp(-d / 7.0)
                        + 0.09 * exp(-d * d / 270.0)
                    let alpha = (a - accumulated) / (1 - accumulated)
                    context.setStrokeColor(gray: 1, alpha: CGFloat(alpha))
                    context.setLineWidth(CGFloat(distance * 2))
                    context.addPath(path)
                    context.strokePath()
                    accumulated = a
                }
            }
            let tile = Tile(image: image, caps: EdgeInsets(top: cap, leading: cap, bottom: cap, trailing: cap))
            cached = (corners, tile)
            return tile
        }
    }
}
#endif
