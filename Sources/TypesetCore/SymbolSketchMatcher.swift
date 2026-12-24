// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation

/// A symbol Typst has a name for, as `Scripts/generate-symbol-shapes.swift`
/// lists it.
public struct TypstSymbol: Identifiable, Hashable, @unchecked Sendable {
    /// What to write in an equation, such as `arrow.r.long`.
    public let name: String
    /// The character or characters it stands for.
    public let text: String
    /// The glyph Typst's math font draws, one em to the unit, y down from the
    /// baseline. Never a mutable path, which is what makes this Sendable.
    public let outline: CGPath

    public var id: String { name }

    public static func == (lhs: TypstSymbol, rhs: TypstSymbol) -> Bool { lhs.name == rhs.name }
    public func hash(into hasher: inout Hasher) { hasher.combine(name) }

    /// What each name stands for, without the selectors that only say which
    /// form of it to draw.
    static let textByName: [String: String] = Dictionary(
        (SymbolSketchMatcher.bundled?.symbols ?? []).map { symbol in
            let scalars = symbol.text.unicodeScalars.filter { !(0xFE00...0xFE0F).contains($0.value) }
            return (symbol.name, String(String.UnicodeScalarView(scalars)))
        },
        uniquingKeysWith: { first, _ in first }
    )
}

/// Finds the symbols that look like a rough sketch.
///
/// A sketch and a symbol are each a cloud of points along their lines, scaled
/// to the same size, and every point knows which way its line runs. How far
/// each cloud's points lie from the nearest of the other's says how alike the
/// two are, whatever the order and direction the strokes were drawn in. The
/// best few dozen are compared again after stretching and shearing the symbol
/// a little to fit, since nobody draws to the font's proportions.
///
/// That alone would take a lopsided Σ for a ≡, whose lines lie much the same.
/// So the two also have to hang together alike, in `StrokeTopology`, and if
/// both are one open line, to run alike from end to end, in `StrokePath`.
public struct SymbolSketchMatcher: Sendable {
    /// A finger, mouse or Pencil's path from touching down to lifting.
    public typealias Stroke = [CGPoint]

    /// The symbols the app ships with, read once, on first use.
    public static let bundled: SymbolSketchMatcher? = {
        guard let url = Bundle(for: BundleToken.self).url(forResource: "symbols", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? SymbolSketchMatcher(data: data)
    }()

    public let symbols: [TypstSymbol]
    /// Each symbol's shapes: an italic letter has its upright form as well.
    private let shapes: [[Shape]]

    private struct Shape {
        let whole: Cloud
        let thinned: Cloud
        let size: (width: Float, height: Float)
        /// Nil for a filled shape, which can be drawn in more ways than one.
        let topology: StrokeTopology?
        /// Nil unless it is one open line.
        let path: StrokePath?

        init(data: Data, topology: Data, line: Data) {
            whole = Cloud(shape: data)
            thinned = whole.thinned
            size = whole.size
            path = StrokePath(data: line)
            self.topology = topology.isEmpty ? nil : StrokeTopology(data: topology)
        }
    }

    /// Added to a symbol's distance, so that of two that fit about as well
    /// the one people use comes first.
    private let handicaps: [Float]

    public init(data: Data) throws {
        struct Row: Decodable {
            var name: String
            var text: String
            /// 0 for the symbols people use most, 2 for those few do.
            var rank: Int
            var shapes: [Data]
            var topologies: [Data]
            var lines: [Data]
            var outline: Data
        }
        let rows = try JSONDecoder().decode([Row].self, from: data)
        symbols = rows.map { TypstSymbol(name: $0.name, text: $0.text, outline: Self.path(from: $0.outline)) }
        shapes = rows.map { row in
            zip(row.shapes, zip(row.topologies, row.lines)).map { Shape(data: $0, topology: $1.0, line: $1.1) }
        }
        handicaps = rows.map { row in
            // `->` drawn at any length means the ordinary arrow first.
            let isLong = row.name.hasSuffix(".long")
            if row.rank == 0 { return isLong ? Self.longHandicap : 0 }
            // Letters and punctuation are on the keyboard already, and so is
            // the look of the Greek and Cyrillic capitals that match them.
            let isTypable = row.text.unicodeScalars.allSatisfy(\.isASCII) || Self.lookLikeLatin.contains(row.text)
            // The more modifiers it takes to name, the rarer it is.
            let modifiers = row.name.lazy.filter { $0 == "." }.count
            return (isTypable ? 0.035 : row.rank == 2 ? 0.03 : 0.02) + 0.003 * Float(modifiers)
        }
    }

    private static let longHandicap: Float = 0.02

    private static let lookLikeLatin: Set<String> = [
        "Α", "Β", "Ε", "Ζ", "Η", "Ι", "Κ", "Μ", "Ν", "Ο", "Ρ", "Τ", "Χ", "Ϝ", "ο", "ш", "Ш",
    ]

    /// The symbols most like the sketch, best first. `canvasSide` is the
    /// shorter side of what it was drawn on, which tells a dot from a disc.
    public func matches(for strokes: [Stroke], canvasSide: CGFloat, limit: Int = 12) -> [TypstSymbol] {
        ranking(of: Sketch(strokes: strokes, dotSize: canvasSide * 0.06)).prefix(limit).map { symbols[$0] }
    }

    /// Indices into `symbols`, best first; the first few dozen are in earnest.
    func ranking(of sketch: Sketch) -> [Int] {
        let cloud = sketch.cloud
        guard !cloud.isEmpty else { return [] }
        let thinned = cloud.thinned, size = cloud.size
        /// What a shape pays for hanging together otherwise than the sketch.
        func misfit(_ shape: Shape) -> Float {
            guard let topology = shape.topology else { return Self.filledHandicap }
            return Self.topologyWeight * min(topology.difference(from: sketch.topology), 4)
        }
        let rough = shapes.indices
            .map { index in
                let nearest = shapes[index].lazy
                    .map { thinned.proportionedDistance(to: $0.thinned, size: size, otherSize: $0.size) + misfit($0) }.min()
                return (index: index, distance: (nearest ?? .infinity) + handicaps[index])
            }
            .sorted { $0.distance < $1.distance }
        // How far each symbol that is one line runs from a sketch that is.
        // Only how much farther than the nearest counts: a lopsided sketch is
        // some way from them all.
        var detours: [Int: Float] = [:]
        if let path = sketch.path {
            for index in shapes.indices {
                if let nearest = shapes[index].lazy.compactMap(\.path).map({ path.distance(to: $0) }).min() { detours[index] = nearest }
            }
        }
        let shortest = detours.values.min() ?? 0
        func detour(_ index: Int) -> Float {
            guard sketch.path != nil else { return shapes[index].contains { $0.path == nil } ? 0 : Self.lineHandicap }
            return detours[index].map { min(Self.detourWeight * ($0 - shortest), Self.greatestDetour) } ?? Self.greatestDetour
        }
        var likely = rough.prefix(Self.refinedCount).map(\.index)
        likely += detours.sorted { $0.value < $1.value }.prefix(Self.followedCount).map(\.key).filter { !likely.contains($0) }
        let refined = likely
            .map { index in
                let nearest = shapes[index].lazy.map { cloud.fittedDistance(to: $0.whole) + misfit($0) }.min()
                return (index: index, distance: (nearest ?? .infinity) + handicaps[index] + detour(index))
            }
            .sorted { $0.distance < $1.distance }
        let isRefined = Set(likely)
        return refined.map(\.index) + rough.map(\.index).filter { !isRefined.contains($0) }
    }

    /// What each piece or hole that doesn't match counts for.
    private static let topologyWeight: Float = 0.03
    /// What a filled shape pays instead: any sketch lies partly over it.
    private static let filledHandicap: Float = 0.02
    /// What running elsewhere counts for between two shapes that are one line,
    /// and the most it can. A symbol that isn't one pays that.
    private static let detourWeight: Float = 0.5
    private static let greatestDetour: Float = 0.02
    /// What a symbol that is one line pays when the sketch isn't.
    private static let lineHandicap: Float = 0.015

    /// How many are for running most like it, however they lie.
    private static let followedCount = 8

    /// A drawing as it is compared: where its lines run, and how they hang
    /// together.
    struct Sketch {
        let cloud: Cloud
        let topology: StrokeTopology
        /// Nil unless it is one open line.
        let path: StrokePath?

        init(strokes: [Stroke], dotSize: CGFloat) {
            cloud = Cloud(strokes: strokes, dotSize: dotSize)
            topology = StrokeTopology(points: cloud.count > 1 ? Cloud.lines(of: strokes) : [])
            path = topology.gaps.isEmpty && topology.holes.allSatisfy { $0 < 0.1 }
                ? StrokePath(strokes: Cloud.normalized(strokes)?.strokes ?? []) : nil
        }
    }

    /// How many of the likeliest symbols are fitted to the sketch.
    private static let refinedCount = 72

    private static func path(from data: Data) -> CGPath {
        let values = data.withUnsafeBytes { buffer in
            (0..<buffer.count / 2).map { Int16(littleEndian: buffer.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) }
        }
        let path = CGMutablePath()
        var index = 0
        func point() -> CGPoint {
            guard index + 1 < values.count else { index = values.count; return .zero }
            defer { index += 2 }
            return CGPoint(x: Double(values[index]) / 1000, y: Double(values[index + 1]) / 1000)
        }
        while index < values.count {
            let code = values[index]
            index += 1
            switch code {
            case 0: path.move(to: point())
            case 1: path.addLine(to: point())
            case 2:
                let control = point()
                path.addQuadCurve(to: point(), control: control)
            case 3:
                let control1 = point(), control2 = point()
                path.addCurve(to: point(), control1: control1, control2: control2)
            default: path.closeSubpath()
            }
        }
        return path.copy() ?? path
    }
}

private final class BundleToken {}

extension SymbolSketchMatcher {
    /// Points along the lines of a shape whose longer side spans -0.5...0.5
    /// and whose shorter is centered on 0.
    ///
    /// Plain arrays of `Float` walked by pointer, because matching runs a few
    /// million comparisons: written with SIMD types or arrays of structs it is
    /// as fast in a release build and a hundred times slower in a debug one.
    struct Cloud: Sendable {
        static let pointCount = 64
        /// What a dot counts for beside lines. Matches the generator.
        private static let pointsPerDot = 4
        /// What a point pays for its line running across the other's, in the
        /// units of position.
        private static let directionWeight: Float = 0.10
        /// How much the worst-fitting points count on top of the average,
        /// so that a missing dot or bar shows.
        private static let outlierWeight: Float = 0.35
        /// What each unit of stretching and shearing costs.
        private static let strainWeight: Float = 0.05

        private(set) var x: [Float] = []
        private(set) var y: [Float] = []
        /// The direction of the line at each point, as the cosine and sine of
        /// twice its angle, so that both ways along it are the same. Zero
        /// where it has none. Scaled to add to a squared distance directly.
        private var u: [Float] = []
        private var v: [Float] = []

        var count: Int { x.count }
        var isEmpty: Bool { x.isEmpty }

        private mutating func append(_ px: Float, _ py: Float, angle: Float?) {
            x.append(px)
            y.append(py)
            u.append(angle.map { cos(2 * $0) * Self.directionWeight / 2 } ?? 0)
            v.append(angle.map { sin(2 * $0) * Self.directionWeight / 2 } ?? 0)
        }

        /// From the bytes `generate-symbol-shapes.swift` writes: x, y and
        /// direction of each point.
        init(shape: Data) {
            let bytes = [UInt8](shape)
            for i in stride(from: 0, to: bytes.count - 2, by: 3) {
                append(
                    Float(bytes[i]) / 250 - 0.5, Float(bytes[i + 1]) / 250 - 0.5,
                    angle: bytes[i + 2] == 255 ? nil : Float(bytes[i + 2]) * .pi / 180
                )
            }
        }

        /// A sketch no bigger than `dotSize` is a dot, whatever it looks like
        /// up close.
        init(strokes: [Stroke], dotSize: CGFloat = 0) {
            guard let (scaled, extent) = Self.normalized(strokes) else { return }
            guard extent > max(dotSize, 1e-6) else {
                append(0, 0, angle: nil)
                return
            }
            let lengths = scaled.map(Self.length)
            let spacing = max(lengths.reduce(0, +) / CGFloat(Self.pointCount), 1e-4)
            for (stroke, length) in zip(scaled, lengths) {
                sample(stroke, length: length, count: max(2, Int((length / spacing).rounded())))
            }
        }

        /// The strokes with their longer side spanning -0.5...0.5, and how
        /// long that was.
        static func normalized(_ strokes: [Stroke]) -> (strokes: [Stroke], extent: CGFloat)? {
            let strokes = strokes.filter { !$0.isEmpty }
            let xs = strokes.joined().map(\.x), ys = strokes.joined().map(\.y)
            guard let left = xs.min(), let right = xs.max(), let top = ys.min(), let bottom = ys.max() else { return nil }
            let extent = max(right - left, bottom - top), scale = max(extent, 1e-6)
            return (strokes.map { stroke in
                stroke.map { CGPoint(x: ($0.x - (left + right) / 2) / scale, y: ($0.y - (top + bottom) / 2) / scale) }
            }, extent)
        }

        private static func length(_ stroke: Stroke) -> CGFloat {
            zip(stroke, stroke.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
        }

        /// Too short to run anywhere, a stroke is a dot.
        private static let dotLength: CGFloat = 0.08

        /// Points close enough together to leave no gaps in the lines.
        static func lines(of strokes: [Stroke]) -> [(x: Float, y: Float)] {
            (normalized(strokes)?.strokes ?? []).flatMap { stroke -> [(x: Float, y: Float)] in
                let start = (x: Float(stroke[0].x), y: Float(stroke[0].y))
                guard length(stroke) > dotLength else { return [start] }
                return [start] + zip(stroke, stroke.dropFirst()).flatMap { a, b in
                    let steps = max(1, Int(hypot(b.x - a.x, b.y - a.y) * 128))
                    return (1...steps).map { step in
                        let t = CGFloat(step) / CGFloat(steps)
                        return (x: Float(a.x + (b.x - a.x) * t), y: Float(a.y + (b.y - a.y) * t))
                    }
                }
            }
        }

        /// Adds `count` points evenly along a stroke, each with the direction
        /// of the stretch around it rather than of the jitter at it.
        private mutating func sample(_ stroke: Stroke, length: CGFloat, count: Int) {
            guard stroke.count > 1, length > Self.dotLength else {
                for _ in 0..<Self.pointsPerDot { append(Float(stroke[0].x), Float(stroke[0].y), angle: nil) }
                return
            }
            var travelled: [CGFloat] = [0]
            for (a, b) in zip(stroke, stroke.dropFirst()) {
                travelled.append(travelled[travelled.count - 1] + hypot(b.x - a.x, b.y - a.y))
            }
            func position(at distance: CGFloat) -> CGPoint {
                let distance = min(max(distance, 0), length)
                let next = travelled.firstIndex { $0 >= distance } ?? travelled.count - 1
                guard next > 0 else { return stroke[0] }
                let span = travelled[next] - travelled[next - 1]
                let fraction = span > 0 ? (distance - travelled[next - 1]) / span : 0
                let a = stroke[next - 1], b = stroke[next]
                return CGPoint(x: a.x + (b.x - a.x) * fraction, y: a.y + (b.y - a.y) * fraction)
            }
            let reach = 0.04
            for i in 0..<count {
                let distance = length * (CGFloat(i) + 0.5) / CGFloat(count)
                let here = position(at: distance)
                let from = position(at: distance - reach), to = position(at: distance + reach)
                let isTurning = hypot(to.x - from.x, to.y - from.y) <= reach / 2
                append(
                    Float(here.x), Float(here.y),
                    angle: isTurning ? nil : Float(atan2(to.y - from.y, to.x - from.x))
                )
            }
        }

        /// Every other point, for a first look. Both kinds of cloud stay
        /// evenly spread: a sketch's points run along its lines, and a
        /// symbol's are listed farthest first.
        var thinned: Cloud {
            guard count > Self.pointCount / 2 else { return self }
            var result = self
            let kept = stride(from: 0, to: count, by: 2)
            result.x = kept.map { x[$0] }
            result.y = kept.map { y[$0] }
            result.u = kept.map { u[$0] }
            result.v = kept.map { v[$0] }
            return result
        }

        /// How unlike two clouds are, and which point of the other each point
        /// lies nearest to.
        private struct Comparison {
            /// 0 for the same shape, about 0.05 for a fair sketch of it.
            var distance: Float
            var nearestToHere: [Int]
            var nearestToThere: [Int]
        }

        private func compared(to other: Cloud) -> Comparison {
            let n = count, m = other.count
            guard n > 0, m > 0 else { return Comparison(distance: .infinity, nearestToHere: [], nearestToThere: []) }
            var here = [Float](repeating: .infinity, count: n), there = [Float](repeating: .infinity, count: m)
            var nearestToHere = [Int](repeating: 0, count: n), nearestToThere = [Int](repeating: 0, count: m)
            x.withUnsafeBufferPointer { x in y.withUnsafeBufferPointer { y in
            u.withUnsafeBufferPointer { u in v.withUnsafeBufferPointer { v in
            other.x.withUnsafeBufferPointer { ox in other.y.withUnsafeBufferPointer { oy in
            other.u.withUnsafeBufferPointer { ou in other.v.withUnsafeBufferPointer { ov in
            there.withUnsafeMutableBufferPointer { there in nearestToThere.withUnsafeMutableBufferPointer { nearestToThere in
                var i = 0
                while i < n {
                    let xi = x[i], yi = y[i], ui = u[i], vi = v[i]
                    var best = Float.infinity
                    var bestIndex = 0
                    var j = 0
                    while j < m {
                        let dx = xi - ox[j], dy = yi - oy[j], du = ui - ou[j], dv = vi - ov[j]
                        let cost = dx * dx + dy * dy + du * du + dv * dv
                        if cost < best { best = cost; bestIndex = j }
                        if cost < there[j] { there[j] = cost; nearestToThere[j] = i }
                        j += 1
                    }
                    here[i] = best
                    nearestToHere[i] = bestIndex
                    i += 1
                }
            } } } } } } } } } }
            return Comparison(
                distance: (Self.summary(here) + Self.summary(there)) / 2,
                nearestToHere: nearestToHere, nearestToThere: nearestToThere
            )
        }

        private static func summary(_ squares: [Float]) -> Float {
            let costs = squares.sorted(by: >)
            let worstCount = max(1, costs.count / 12)
            var total: Float = 0, worst: Float = 0
            var i = 0
            while i < costs.count {
                let cost = costs[i].squareRoot()
                total += cost
                if i < worstCount { worst += cost }
                i += 1
            }
            return total / Float(costs.count) + outlierWeight * worst / Float(worstCount)
        }

        /// The width and height the points span.
        var size: (width: Float, height: Float) {
            guard let left = x.min(), let right = x.max(), let top = y.min(), let bottom = y.max() else { return (0, 0) }
            return (right - left, bottom - top)
        }

        /// The distance once `other` has been widened or narrowed to the
        /// proportions of this, within reason: a first look, for finding the
        /// shapes worth fitting properly. Takes both sizes, which the caller
        /// works out once.
        func proportionedDistance(to other: Cloud, size: (width: Float, height: Float), otherSize: (width: Float, height: Float)) -> Float {
            let plain = compared(to: other).distance
            let across = min(max(size.width / max(otherSize.width, 0.01), 0.55), 1.8)
            let down = min(max(size.height / max(otherSize.height, 0.01), 0.55), 1.8)
            // A line has no proportions to match, and like ones need no
            // matching.
            guard min(size.width, size.height, otherSize.width, otherSize.height) > 0.12,
                  max(across, 1 / across, down, 1 / down) > 1.05 else { return plain }
            let stretch = Transform(xx: across, xy: 0, yx: 0, yy: down, dx: 0, dy: 0)
            return min(plain, compared(to: other.applying(stretch)).distance + Self.strainWeight * stretch.strain)
        }

        /// The distance once `other` has been stretched, sheared and shifted
        /// to fit, plus a charge for how much of that it took.
        func fittedDistance(to other: Cloud) -> Float {
            var comparison = compared(to: other)
            var best = comparison.distance
            for _ in 0..<4 {
                guard let transform = transform(laying: other, onto: comparison) else { break }
                comparison = compared(to: other.applying(transform))
                best = min(best, comparison.distance + Self.strainWeight * transform.strain)
            }
            return best
        }

        /// Takes (x, y) to (xx·x + yx·y + dx, xy·x + yy·y + dy).
        private struct Transform {
            var xx: Float
            var xy: Float
            var yx: Float
            var yy: Float
            var dx: Float
            var dy: Float

            /// How far from leaving the shape alone.
            var strain: Float {
                ((xx - 1) * (xx - 1) + xy * xy + yx * yx + (yy - 1) * (yy - 1)).squareRoot()
            }
        }

        private func applying(_ t: Transform) -> Cloud {
            var result = self
            var i = 0
            while i < count {
                result.x[i] = t.xx * x[i] + t.yx * y[i] + t.dx
                result.y[i] = t.xy * x[i] + t.yy * y[i] + t.dy
                i += 1
            }
            return result
        }

        /// The affine map of `other` that best lays it on this, pairing the
        /// points as `comparison` found them nearest. Pulled toward leaving it
        /// alone, which also keeps a straight line solvable.
        private func transform(laying other: Cloud, onto comparison: Comparison) -> Transform? {
            let n = Float(count + other.count)
            guard n > 0 else { return nil }
            var fromX: Float = 0, fromY: Float = 0, toX: Float = 0, toY: Float = 0
            func eachPair(_ body: (_ here: Int, _ there: Int) -> Void) {
                for (i, j) in comparison.nearestToHere.enumerated() { body(i, j) }
                for (j, i) in comparison.nearestToThere.enumerated() { body(i, j) }
            }
            eachPair { i, j in fromX += other.x[j]; fromY += other.y[j]; toX += x[i]; toY += y[i] }
            fromX /= n; fromY /= n; toX /= n; toY /= n
            let stiffness = 0.02 * n
            var pxx = stiffness, pyy = stiffness, pxy: Float = 0
            var qxx = stiffness, qxy: Float = 0, qyx: Float = 0, qyy = stiffness
            eachPair { i, j in
                let px = other.x[j] - fromX, py = other.y[j] - fromY
                let qx = x[i] - toX, qy = y[i] - toY
                pxx += px * px; pyy += py * py; pxy += px * py
                qxx += qx * px; qxy += qy * px
                qyx += qx * py; qyy += qy * py
            }
            let determinant = pxx * pyy - pxy * pxy
            guard determinant > 1e-6 else { return nil }
            let xx = (qxx * pyy - qyx * pxy) / determinant, xy = (qxy * pyy - qyy * pxy) / determinant
            let yx = (qyx * pxx - qxx * pxy) / determinant, yy = (qyy * pxx - qxy * pxy) / determinant
            return Transform(
                xx: xx, xy: xy, yx: yx, yy: yy,
                dx: toX - xx * fromX - yx * fromY, dy: toY - xy * fromX - yy * fromY
            )
        }
    }
}
