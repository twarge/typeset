// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// How a drawing hangs together, whatever its proportions: its separate
/// pieces and the holes it encloses.
///
/// Neither can just be counted. A circle drawn by hand has a gap or an
/// overshoot where its ends meet. So the lines are thickened little by little
/// until they fill everything, keeping track of how long each piece stays
/// apart and each hole stays open: the drawing's persistent homology. A gap
/// that is a slip closes at once, and one that is meant stays open for long.
///
/// `generate-symbol-shapes.swift` is compiled with this file, so that symbols
/// and sketches are measured alike.
struct StrokeTopology: Sendable, Equatable {
    /// How thick the lines were when each piece but the last joined another,
    /// longest apart first. All lengths are in units of the longer side.
    var gaps: [Float]
    /// How much thicker the lines got between closing around each hole and
    /// filling it, longest open first. Less for one the lines had to thicken
    /// to close around, like the notches of a Σ.
    var holes: [Float]

    /// Anything that lasted less is a slip of the pen or of the grid.
    private static let least: Float = 0.02
    /// Only so many are worth comparing.
    private static let most = 6

    init(gaps: [Float], holes: [Float]) {
        self.gaps = gaps
        self.holes = holes
    }

    /// Of points close enough together to make up the lines, spanning
    /// -0.5...0.5 along the longer side.
    init(points: [(x: Float, y: Float)]) {
        let cells = 64, side = cells + 3
        var distance = [Float](repeating: .infinity, count: side * side)
        for point in points {
            let x = Int(((point.x + 0.5) * Float(cells)).rounded()) + 1, y = Int(((point.y + 0.5) * Float(cells)).rounded()) + 1
            guard x > 0, y > 0, x < side - 1, y < side - 1 else { continue }
            distance[y * side + x] = 0
        }
        Self.spread(&distance, side: side)
        let order = distance.indices.sorted { distance[$0] < distance[$1] }
        let unit = 1 / Float(cells)

        // Pieces, as the ink rises over the grid.
        var gaps: [Float] = [], holes: [Float] = []
        var parent = [Int](repeating: -1, count: side * side + 1)
        func root(_ cell: Int) -> Int {
            var cell = cell
            while parent[cell] != cell {
                parent[cell] = parent[parent[cell]]
                cell = parent[cell]
            }
            return cell
        }
        for cell in order {
            parent[cell] = cell
            let x = cell % side, y = cell / side
            for dy in -1...1 {
                for dx in -1...1 where x + dx >= 0 && x + dx < side && y + dy >= 0 && y + dy < side {
                    let near = (y + dy) * side + x + dx
                    guard parent[near] >= 0 else { continue }
                    let a = root(cell), b = root(near)
                    guard a != b else { continue }
                    // Only the ink's own pieces count, which start at zero.
                    if distance[a] == 0, distance[b] == 0 { gaps.append(2 * distance[cell] * unit) }
                    if distance[a] <= distance[b] { parent[b] = a } else { parent[a] = b }
                }
            }
        }

        // Holes, as it recedes: each is a pool of background, deepest at its
        // root, until it joins a deeper one. The last cell is all around.
        let outside = side * side
        distance.append(.infinity)
        parent = [Int](repeating: -1, count: side * side + 1)
        parent[outside] = outside
        for cell in order.reversed() where distance[cell] > 0 {
            parent[cell] = cell
            let x = cell % side, y = cell / side
            for near in [
                x > 0 ? cell - 1 : outside, x < side - 1 ? cell + 1 : outside,
                y > 0 ? cell - side : outside, y < side - 1 ? cell + side : outside,
            ] where parent[near] >= 0 {
                let a = root(cell), b = root(near)
                guard a != b else { continue }
                let deepest = min(distance[a], distance[b]), lasted = deepest - distance[cell]
                holes.append(2 * lasted * lasted / deepest * unit)
                if distance[a] >= distance[b] { parent[b] = a } else { parent[a] = b }
            }
        }
        // What is still closed off when only the lines are left.
        for cell in distance.indices where parent[cell] == cell && cell != outside {
            holes.append(2 * distance[cell] * unit)
        }
        self.gaps = Self.lasting(gaps)
        self.holes = Self.lasting(holes)
    }

    private static func lasting(_ lengths: [Float]) -> [Float] {
        Array(lengths.filter { $0 > least }.sorted(by: >).prefix(most))
    }

    /// As `symbols.json` holds it: how many gaps there are, then the gaps and
    /// the holes, in 250ths.
    var data: Data {
        Data([UInt8(gaps.count)] + (gaps + holes).map { UInt8(max(0, min(250, ($0 * 250).rounded()))) })
    }

    init(data: Data) {
        let lengths = data.dropFirst().map { Float($0) / 250 }, count = Int(data.first ?? 0)
        self.init(gaps: Array(lengths.prefix(count)), holes: Array(lengths.dropFirst(count)))
    }

    /// Turns a grid of zeros and infinities into each cell's distance from the
    /// nearest zero, in two sweeps that carry over the nearest one's place.
    private static func spread(_ distance: inout [Float], side: Int) {
        var nearest = distance.indices.map { distance[$0] == 0 ? $0 : -1 }
        func sweep(_ cells: some Sequence<Int>, _ steps: [(Int, Int)]) {
            for cell in cells where distance[cell] > 0 {
                let x = cell % side, y = cell / side
                for (dx, dy) in steps where x + dx >= 0 && x + dx < side && y + dy >= 0 && y + dy < side {
                    let source = nearest[(y + dy) * side + x + dx]
                    guard source >= 0 else { continue }
                    let ax = Float(x - source % side), ay = Float(y - source / side)
                    let away = (ax * ax + ay * ay).squareRoot()
                    if away < distance[cell] { distance[cell] = away; nearest[cell] = source }
                }
            }
        }
        let before = [(-1, 0), (-1, -1), (0, -1), (1, -1)], after = before.map { (-$0.0, -$0.1) }
        for _ in 0..<2 {
            sweep(0..<side * side, before)
            sweep((0..<side * side).reversed(), after)
        }
    }

    /// 0 for two that hang together alike, and about 1 more for each piece or
    /// hole that one has and the other hasn't. A narrow hole counts for less,
    /// like the one inside the doubled bar of an ℝ, which many draw as one.
    func difference(from other: StrokeTopology) -> Float {
        func compare(_ a: [Float], _ b: [Float], _ scale: Float) -> Float {
            (0..<max(a.count, b.count)).reduce(0) { total, i in
                func weight(_ list: [Float]) -> Float { i < list.count ? 1 - exp(-(list[i] / scale) * (list[i] / scale)) : 0 }
                return total + abs(weight(a) - weight(b))
            }
        }
        return compare(gaps, other.gaps, 0.12) + compare(holes, other.holes, 0.3)
    }
}
