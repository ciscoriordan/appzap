import SwiftUI

struct RayGunShot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let trigger: Int

    private struct Frame: Sendable {
        var visibility = 0.0
        var recoil = 0.0
        var beam = 0.0
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            if !reduceMotion {
                Color.clear
                    .keyframeAnimator(initialValue: Frame(), trigger: trigger) { _, frame in
                        if frame.visibility > 0 {
                            shot(in: size, frame: frame)
                        }
                    } keyframes: { _ in
                        KeyframeTrack(\.visibility) {
                            LinearKeyframe(1, duration: 0.065)
                            LinearKeyframe(1, duration: 0.18)
                            CubicKeyframe(0, duration: 0.24)
                        }
                        KeyframeTrack(\.recoil) {
                            LinearKeyframe(0, duration: 0.065)
                            LinearKeyframe(1, duration: 0.075)
                            CubicKeyframe(0, duration: 0.34)
                        }
                        KeyframeTrack(\.beam) {
                            LinearKeyframe(1, duration: 0.09)
                            LinearKeyframe(0.75, duration: 0.09)
                            CubicKeyframe(0, duration: 0.22)
                        }
                    }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private nonisolated func shot(in size: CGSize, frame: Frame) -> some View {
        let spark = Color(red: 1, green: 118 / 255.0, blue: 72 / 255.0)
        let side = min(size.width * 0.27, size.height * 0.43, 185)
        let position = CGPoint(x: size.width * 0.70 - frame.recoil * 15,
                               y: size.height * 0.51 + frame.recoil * 5)
        let muzzle = CGPoint(x: side * 0.923, y: side * 0.282)
        let reach = side + size.width * 0.4
        let end = CGPoint(x: reach, y: muzzle.y - (reach - muzzle.x) * 0.04)
        return Image("RayGun")
            .resizable()
            .interpolation(.high)
            .frame(width: side, height: side)
            .overlay(alignment: .topLeading) {
                Canvas { context, _ in
                    var ray = Path()
                    ray.move(to: muzzle)
                    ray.addLine(to: end)
                    var glow = context
                    glow.addFilter(.blur(radius: 11))
                    glow.stroke(ray, with: .color(spark.opacity(frame.beam)),
                                style: StrokeStyle(lineWidth: 24 * frame.beam, lineCap: .round))
                    context.stroke(ray, with: .color(spark.opacity(frame.beam)),
                                   style: StrokeStyle(lineWidth: 7 * frame.beam, lineCap: .round))
                    context.stroke(ray, with: .color(.white.opacity(frame.beam)),
                                   style: StrokeStyle(lineWidth: 2 * frame.beam, lineCap: .round))
                }
                .frame(width: reach, height: side)
            }
            .rotation3DEffect(.degrees(frame.recoil * -17), axis: (x: 0.25, y: 1, z: 0),
                              perspective: 0.56)
            .rotationEffect(.degrees(frame.recoil * -6))
            .position(position)
            .opacity(frame.visibility)
            .clipped()
    }
}
