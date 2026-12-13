import SwiftUI

/// The three heights of the DirectiveKit mark. All are 22 points wide.
public enum DirectiveMarkHeight: Sendable, CaseIterable {
    /// 14.7 points tall, for a slot less than 0.8 as tall as the mark is wide.
    case slim
    /// 16.2 points tall.
    case medium
    /// 17.6 points tall. The DirectiveKit icon, and the default.
    case tall
}

/// The mark for spoken commands. `DirectiveCommandButton` draws it; use it alone
/// only on another control that starts listening. While listening the tip stays still and each
/// ring opens and closes by its own diameter as the voice travels away from the tip.
public struct DirectiveVoiceMark: View {
    private let phase: DirectiveVoiceSession.Phase
    private let level: Double
    private let idleColor: Color
    private let height: DirectiveMarkHeight
    private let scale: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var voice = DirectiveVoiceTrail()
    @State private var moving = false

    /// - Parameters:
    ///   - level: `DirectiveSpeechInput.inputLevel`, from 0 to 1.
    ///   - idleColor: The color at rest. While listening the mark takes the tint.
    ///   - scale: Optical scale factor applied uniformly around the mark center (default `1.0`).
    public init(
        phase: DirectiveVoiceSession.Phase, level: Double, idleColor: Color = .primary,
        height: DirectiveMarkHeight = .tall, scale: Double = 1.0
    ) {
        self.phase = phase
        self.level = level
        self.idleColor = idleColor
        self.height = height
        self.scale = scale.isFinite ? min(max(scale, 0.5), 1.5) : 1.0
    }

    public var body: some View {
        let listening = phase == .listening
        let spring = height.spring
        let frameWidth = (22 * scale).rounded(.up) + (listening ? (2 * scale).rounded(.up) : 0)
        let frameHeight = (21 * scale).rounded(.up)
        let dotSize = max(3, (4 * scale).rounded())
        ZStack(alignment: .topTrailing) {
            TimelineView(.animation(minimumInterval: 1 / 60, paused: !moving || reduceMotion)) { context in
                let sizes = moving && !reduceMotion ? voice.sizes(at: context.date.timeIntervalSinceReferenceDate)
                    : DirectiveMarkSpring.atRest
                Mark(spring: spring, sizes: sizes, scale: scale)
                    .fill(listening ? AnyShapeStyle(.tint) : AnyShapeStyle(idleColor))
            }
            .frame(width: frameWidth, height: frameHeight)
            if listening {
                Circle().fill(.tint).frame(width: dotSize, height: dotSize)
                    .offset(x: 2 * scale)
            }
        }
        .onChange(of: level) { _, level in
            voice.hear(level, at: Date.timeIntervalSinceReferenceDate)
        }
        .task(id: listening) {
            if listening {
                voice.start(at: Date.timeIntervalSinceReferenceDate)
                moving = true
            } else if moving {
                voice.stop(at: Date.timeIntervalSinceReferenceDate)
                do { try await Task.sleep(for: .seconds(DirectiveVoiceTrail.settle)) } catch { return }
                moving = false
            }
        }
        .accessibilityHidden(true)
    }

    private struct Mark: Shape {
        let spring: DirectiveMarkSpring
        let sizes: [Double]
        let scale: Double

        func path(in rect: CGRect) -> Path {
            let base = spring.parts(sizes: sizes).reduce(into: Path()) { $0.addPath($1) }
            guard abs(scale - 1.0) > 0.0001 else {
                return base.offsetBy(dx: rect.midX - 12, dy: rect.midY - 12)
            }
            let transform = CGAffineTransform(translationX: rect.midX, y: rect.midY)
                .scaledBy(x: scale, y: scale)
                .translatedBy(x: -12, y: -12)
            return base.applying(transform)
        }
    }
}

/// The last half second of the voice. Each ring hears it a little after the one before.
@MainActor final class DirectiveVoiceTrail {
    static let settle = 0.25
    private static let meterInterval = 0.06
    private static let step = 0.05
    private var heard: [(time: Double, loudness: Double)] = []
    private var started = -Double.infinity
    private var stopped = -Double.infinity

    func start(at time: Double) {
        heard = []
        started = time
        stopped = .infinity
    }

    func stop(at time: Double) { stopped = time }

    func hear(_ level: Double, at time: Double) {
        // The meter is linear, and ordinary speech sits near 0.2 to 0.4 of it.
        let loudness = min(max((max(level, 0).squareRoot() - 0.12) * 1.5, 0), 1)
        heard.removeAll { $0.time < time - 1 }
        heard.append((time, loudness))
    }

    /// A diameter for each ring, where 1 is the mark at rest.
    func sizes(at time: Double) -> [Double] {
        let blend = min(max((time - started) / Self.settle, 0), 1) * min(max(1 - (time - stopped) / Self.settle, 0), 1)
        let eased = blend * blend * (3 - 2 * blend)
        return DirectiveMarkSpring.widest.enumerated().map { ring, widest in
            let quiet = 0.42 + 0.05 * sin(time.truncatingRemainder(dividingBy: 1_000) * 2.6 - Double(ring) * 0.9)
            let live = quiet + (widest - quiet) * loudness(at: time - Self.meterInterval - Self.step * Double(ring))
            return 1 + (live - 1) * eased
        }
    }

    private func loudness(at time: Double) -> Double {
        guard let next = heard.firstIndex(where: { $0.time > time }) else { return heard.last?.loudness ?? 0 }
        guard next > 0 else { return 0 }
        let from = heard[next - 1], to = heard[next]
        let begin = max(from.time, to.time - Self.meterInterval)
        let progress = max(0, (time - begin) / max(to.time - begin, 0.001))
        return from.loudness + (to.loudness - from.loudness) * progress
    }
}

/// A level spring of flat strip with its far side cut away, seen slightly from the left.
/// Coordinates are on a 24-unit grid centred on 12, 12.
struct DirectiveMarkSpring: Sendable {
    struct Ring: Sendable {
        let diameter: Double
        let slope: Double
        let x: Double
    }

    static let atRest = [Double](repeating: 1, count: 6)
    /// As far as each ring opens without touching its neighbor or leaving a 21-point slot.
    static let widest = [1.2, 1.15, 1.15, 1.15, 1.15, 1.2]
    private static let strip = 1.7
    private static let pitch = 3.8
    private static let turn = 16 * Double.pi / 180

    let scale: Double
    let rings: [Ring]
    let tip: [Double]

    /// The tip, then each ring from left to right.
    func parts(sizes: [Double]) -> [Path] {
        var tipPath = Path()
        tipPath.addLines(stride(from: 0, to: tip.count - 1, by: 2).map { CGPoint(x: tip[$0], y: tip[$0 + 1]) })
        tipPath.closeSubpath()
        var neighbor = tipPath.boundingRect.height / 2
        var parts = [tipPath]
        for (index, ring) in rings.enumerated() {
            let half = (ring.diameter * sizes[index] / 2 + abs(ring.slope) * Self.strip / 2) * scale
            parts.append(path(ring, size: sizes[index], half: half, neighbor: neighbor, index: index))
            neighbor = half
        }
        return parts
    }

    private func path(_ ring: Ring, size: Double, half: Double, neighbor: Double, index: Int) -> Path {
        // On the growing side a fold shows only while the ring stands clear above its neighbor.
        let fold = index > 2 ? 0 : min(max((0.866 * half - neighbor) / 0.5, 0), 1) * 30
        let bottom = index > 2 ? -120 : -90 - fold, top = 90 + fold
        // The front keeps its column and the slant keeps its angle as the ring closes.
        let radius = ring.diameter * size / 2
        let x = ring.x + scale * (ring.diameter / 2 - radius) * sin(Self.turn) + (index == 2 ? 0.4 * max(1 - size, 0) : 0)
        let lean = min(size, 1)

        func point(_ degrees: Double, _ edge: Double) -> CGPoint {
            let angle = degrees * .pi / 180
            let along = -degrees / 360 * Self.pitch * lean + edge * Self.strip / 2
            let depth = (radius + ring.slope * edge * Self.strip / 2) * cos(angle)
            return CGPoint(x: x + scale * (along * cos(Self.turn) + depth * sin(Self.turn)), y: 12 - half * sin(angle))
        }

        // Every facet winds the same way, so the folds join the strip under the nonzero rule.
        var path = Path()
        let count = 44
        for step in 0..<count {
            let from = bottom + (top - bottom) * Double(step) / Double(count)
            let to = bottom + (top - bottom) * Double(step + 1) / Double(count)
            var facet = [point(from, -1), point(from, 1), point(to, 1), point(to, -1)]
            let area = facet.indices.reduce(0) { sum, corner in
                let a = facet[corner], b = facet[(corner + 1) % 4]
                return sum + a.x * b.y - b.x * a.y
            }
            if area < 0 { facet.reverse() }
            path.addLines(facet)
            path.closeSubpath()
        }
        return path
    }
}
