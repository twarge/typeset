// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation

/// A drawing that is one line from end to end, like Σ, ⊂ or ∫. All of those
/// hang together the same way, and what tells them apart is the order of the
/// turns: following two of them side by side shows it, however lopsided one is.
struct StrokePath: Sendable {
    static let count = 32
    /// How near the ends of two strokes are when they are meant to meet.
    private static let reach: CGFloat = 0.12
    /// What running the opposite way counts for beside being elsewhere.
    private static let directionWeight: Float = 0.12

    private var x: [Float] = []
    private var y: [Float] = []

    /// Evenly along `line`, which spans -0.5...0.5 along its longer side.
    init?(line: [CGPoint]) {
        var travelled: [CGFloat] = [0]
        for (a, b) in zip(line, line.dropFirst()) { travelled.append(travelled[travelled.count - 1] + hypot(b.x - a.x, b.y - a.y)) }
        guard let length = travelled.last, length > 0.5 else { return nil }
        var next = 1
        for step in 0..<Self.count {
            let distance = length * CGFloat(step) / CGFloat(Self.count - 1)
            while next < line.count - 1, travelled[next] < distance { next += 1 }
            let span = travelled[next] - travelled[next - 1]
            let t = span > 0 ? min(1, max(0, (distance - travelled[next - 1]) / span)) : 0
            x.append(Float(line[next - 1].x + (line[next].x - line[next - 1].x) * t))
            y.append(Float(line[next - 1].y + (line[next].y - line[next - 1].y) * t))
        }
    }

    /// The strokes joined where their ends meet, if that makes one open line
    /// of them all. They are normalized as for `init(line:)`.
    init?(strokes: [[CGPoint]]) {
        var rest = strokes.filter { $0.count > 1 }
        guard rest.count == strokes.count, var line = rest.popLast() else { return nil }
        func gap(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
        while !rest.isEmpty {
            let joins = rest.indices.flatMap { i -> [(gap: CGFloat, line: [CGPoint], used: Int)] in
                let stroke = rest[i], reversed = Array(stroke.reversed())
                return [
                    (gap(line[line.count - 1], stroke[0]), line + stroke, i),
                    (gap(line[line.count - 1], reversed[0]), line + reversed, i),
                    (gap(line[0], reversed[0]), stroke + line, i),
                    (gap(line[0], stroke[0]), reversed + line, i),
                ]
            }
            guard let best = joins.min(by: { $0.gap < $1.gap }), best.gap < Self.reach else { return nil }
            line = best.line
            rest.remove(at: best.used)
        }
        guard gap(line[0], line[line.count - 1]) > Self.reach else { return nil }
        self.init(line: line)
    }

    /// As `symbols.json` holds it: x and y of each point, in 250ths.
    var data: Data {
        func byte(_ value: Float) -> UInt8 { UInt8(max(0, min(250, ((value + 0.5) * 250).rounded()))) }
        return Data(x.indices.flatMap { [byte(x[$0]), byte(y[$0])] })
    }

    init?(data: Data) {
        guard data.count == 2 * Self.count else { return nil }
        let values = data.map { Float($0) / 250 - 0.5 }
        x = stride(from: 0, to: values.count, by: 2).map { values[$0] }
        y = stride(from: 1, to: values.count, by: 2).map { values[$0] }
    }

    private var reversed: StrokePath {
        var result = self
        result.x.reverse()
        result.y.reverse()
        return result
    }

    /// How far apart the two run on average once `other` is stretched and
    /// sheared to fit, whichever end each was started from.
    func distance(to other: StrokePath) -> Float {
        min(fittedDistance(to: other), fittedDistance(to: other.reversed))
    }

    private func fittedDistance(to other: StrokePath) -> Float {
        var other = other
        var (best, pairs) = aligned(with: other)
        for _ in 0..<2 {
            guard let strain = other.fit(to: self, pairs: pairs) else { break }
            let next = aligned(with: other)
            pairs = next.pairs
            best = min(best, next.distance + 0.05 * strain)
        }
        return best
    }

    /// Follows both lines at once, waiting on one wherever the other has
    /// farther to go: dynamic time warping.
    private func aligned(with other: StrokePath) -> (distance: Float, pairs: [(here: Int, there: Int)]) {
        let n = Self.count
        let (u, v) = directions, (ou, ov) = other.directions
        var total = [Float](repeating: .infinity, count: n * n), steps = [UInt8](repeating: 0, count: n * n)
        x.withUnsafeBufferPointer { x in y.withUnsafeBufferPointer { y in
        u.withUnsafeBufferPointer { u in v.withUnsafeBufferPointer { v in
        other.x.withUnsafeBufferPointer { ox in other.y.withUnsafeBufferPointer { oy in
        ou.withUnsafeBufferPointer { ou in ov.withUnsafeBufferPointer { ov in
        total.withUnsafeMutableBufferPointer { total in steps.withUnsafeMutableBufferPointer { steps in
            var i = 0
            while i < n {
                var j = 0
                while j < n {
                    let dx = x[i] - ox[j], dy = y[i] - oy[j], du = u[i] - ou[j], dv = v[i] - ov[j]
                    let cost = (dx * dx + dy * dy + du * du + dv * dv).squareRoot()
                    var best: Float = i == 0 && j == 0 ? 0 : .infinity
                    var step: UInt8 = 0
                    // A step along both counts twice, so that no way round is
                    // shorter for having fewer steps.
                    if i > 0, j > 0, total[(i - 1) * n + j - 1] + cost < best { best = total[(i - 1) * n + j - 1] + cost; step = 1 }
                    if i > 0, total[(i - 1) * n + j] < best { best = total[(i - 1) * n + j]; step = 2 }
                    if j > 0, total[i * n + j - 1] < best { best = total[i * n + j - 1]; step = 3 }
                    total[i * n + j] = best + cost
                    steps[i * n + j] = step
                    j += 1
                }
                i += 1
            }
        } } } } } } } } } }
        var pairs: [(here: Int, there: Int)] = []
        var i = n - 1, j = n - 1
        while true {
            pairs.append((i, j))
            switch steps[i * n + j] {
            case 1: i -= 1; j -= 1
            case 2: i -= 1
            case 3: j -= 1
            default: return (total[n * n - 1] / Float(2 * n), pairs)
            }
        }
    }

    /// The way the line runs at each point, scaled to add to a distance.
    private var directions: (u: [Float], v: [Float]) {
        let last = Self.count - 1
        var u: [Float] = [], v: [Float] = []
        for i in 0...last {
            let dx = x[min(i + 1, last)] - x[max(i - 1, 0)], dy = y[min(i + 1, last)] - y[max(i - 1, 0)]
            let length = max((dx * dx + dy * dy).squareRoot(), 1e-6)
            u.append(dx / length * Self.directionWeight / 2)
            v.append(dy / length * Self.directionWeight / 2)
        }
        return (u, v)
    }

    /// Stretches, shears and shifts this to lie on `target`, and says how
    /// much that took.
    private mutating func fit(to target: StrokePath, pairs: [(here: Int, there: Int)]) -> Float? {
        let n = Float(pairs.count)
        var fromX: Float = 0, fromY: Float = 0, toX: Float = 0, toY: Float = 0
        for (i, j) in pairs { fromX += x[j]; fromY += y[j]; toX += target.x[i]; toY += target.y[i] }
        fromX /= n; fromY /= n; toX /= n; toY /= n
        // Pulled toward leaving the shape alone.
        var xx = 0.02 * n, yy = 0.02 * n, xy: Float = 0
        var ax = 0.02 * n, ay: Float = 0, bx: Float = 0, by = 0.02 * n
        for (i, j) in pairs {
            let px = x[j] - fromX, py = y[j] - fromY, qx = target.x[i] - toX, qy = target.y[i] - toY
            xx += px * px; yy += py * py; xy += px * py
            ax += px * qx; ay += py * qx; bx += px * qy; by += py * qy
        }
        let determinant = xx * yy - xy * xy
        guard determinant > 1e-9 else { return nil }
        let a = (ax * yy - ay * xy) / determinant, b = (ay * xx - ax * xy) / determinant
        let c = (bx * yy - by * xy) / determinant, d = (by * xx - bx * xy) / determinant
        // Turned inside out, it is another shape.
        guard a * d - b * c > 0.1 else { return nil }
        for i in x.indices {
            let px = x[i] - fromX, py = y[i] - fromY
            x[i] = a * px + b * py + toX
            y[i] = c * px + d * py + toY
        }
        return ((a - 1) * (a - 1) + b * b + c * c + (d - 1) * (d - 1)).squareRoot()
    }
}
