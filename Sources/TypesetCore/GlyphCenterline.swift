// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation

/// Finds the lines a pen would follow to write a printed character, by thinning
/// its outline until only those are left. This is how a symbol no single-line
/// font has is still written by hand.
enum GlyphCenterline {
    /// The longer side of the outline as it is thinned, in pixels.
    private static let side = 120
    private static let margin = 3

    /// The strokes of `outline`, in its own coordinates. A solid shape comes
    /// back as its edge.
    static func strokes(of outline: CGPath) -> [[CGPoint]] {
        let box = outline.boundingBoxOfPath
        let longest = max(box.width, box.height)
        guard longest > 0, longest.isFinite else { return [] }
        let scale = CGFloat(side) / longest
        let width = Int((box.width * scale).rounded(.up)) + 2 * margin
        let height = Int((box.height * scale).rounded(.up)) + 2 * margin
        var grid = Grid(width: width, height: height)
        guard grid.fill(outline, box: box, scale: scale, margin: margin) else { return [] }

        func place(_ x: Double, _ y: Double) -> CGPoint {
            CGPoint(
                x: box.minX + (x + 0.5 - Double(margin)) / scale,
                y: box.minY + (y + 0.5 - Double(margin)) / scale
            )
        }

        var strokes: [[CGPoint]] = []
        for dot in grid.takeDots(side: side) {
            // A dot is drawn as a small loop, as wide as half of it.
            strokes.append((0...8).map { step in
                let angle = Double(step) / 8 * 2 * .pi
                return place(dot.x + dot.radius * 0.5 * cos(angle), dot.y + dot.radius * 0.5 * sin(angle))
            })
        }
        let passes = grid.thin()
        guard passes <= side / 8 else { return strokes + edges(of: outline) }
        for line in grid.trace(shortestSpur: 2 * passes + 2) {
            strokes.append(simplified(line.map { (Double($0 % width), Double($0 / width)) }, tolerance: 0.9)
                .map { place($0.0, $0.1) })
        }
        return strokes
    }

    private static func edges(of outline: CGPath) -> [[CGPoint]] {
        var result: [[CGPoint]] = []
        outline.flattened(threshold: 0.2).applyWithBlock { pointer in
            let element = pointer.pointee
            switch element.type {
            case .moveToPoint: result.append([element.points[0]])
            case .addLineToPoint: result[result.count - 1].append(element.points[0])
            case .closeSubpath: result.last?.first.map { result[result.count - 1].append($0) }
            default: break
            }
        }
        return result.filter { $0.count > 1 }
    }

    /// Ramer–Douglas–Peucker: the fewest points that stay within `tolerance`.
    private static func simplified(_ line: [(Double, Double)], tolerance: Double) -> [(Double, Double)] {
        guard line.count > 2, let first = line.first, let last = line.last else { return line }
        let dx = last.0 - first.0, dy = last.1 - first.1
        let length = (dx * dx + dy * dy).squareRoot()
        var farthest = 0, distance = 0.0
        for index in 1..<(line.count - 1) {
            let x = line[index].0 - first.0, y = line[index].1 - first.1
            // From a loop's one end, plain distance.
            let away = length < 1e-9 ? (x * x + y * y).squareRoot() : abs(x * dy - y * dx) / length
            if away > distance { (farthest, distance) = (index, away) }
        }
        guard distance > tolerance else { return [first, last] }
        return simplified(Array(line[...farthest]), tolerance: tolerance).dropLast()
            + simplified(Array(line[farthest...]), tolerance: tolerance)
    }

    // MARK: Pixels

    private struct Grid {
        let width: Int
        let height: Int
        private var ink: [Bool]

        init(width: Int, height: Int) {
            self.width = width
            self.height = height
            ink = Array(repeating: false, count: width * height)
        }

        mutating func fill(_ path: CGPath, box: CGRect, scale: CGFloat, margin: Int) -> Bool {
            var bytes = [UInt8](repeating: 0, count: width * height)
            let isDrawn = bytes.withUnsafeMutableBytes { buffer in
                guard let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
                ) else { return false }
                // The outline's y runs down, the context's up.
                context.translateBy(x: CGFloat(margin), y: CGFloat(height - margin))
                context.scaleBy(x: scale, y: -scale)
                context.translateBy(x: -box.minX, y: -box.minY)
                context.setFillColor(gray: 1, alpha: 1)
                context.addPath(path)
                context.fillPath()
                return true
            }
            ink = bytes.map { $0 > 110 }
            // Nothing on the rim, so that a pixel always has eight neighbors.
            for x in 0..<width { ink[x] = false; ink[(height - 1) * width + x] = false }
            for y in 0..<height { ink[y * width] = false; ink[y * width + width - 1] = false }
            return isDrawn && ink.contains(true)
        }

        /// Takes out the pieces that are small and round, which thinning would
        /// leave nothing of. Alone, a round shape is a dot only if it is solid.
        mutating func takeDots(side: Int) -> [(x: Double, y: Double, radius: Double)] {
            var seen = [Bool](repeating: false, count: ink.count)
            var pieces: [[Int]] = []
            for start in ink.indices where ink[start] && !seen[start] {
                var piece = [start]
                seen[start] = true
                var next = 0
                while next < piece.count {
                    let pixel = piece[next]
                    next += 1
                    for neighbor in ring(around: pixel) where ink[neighbor] && !seen[neighbor] {
                        seen[neighbor] = true
                        piece.append(neighbor)
                    }
                }
                pieces.append(piece)
            }
            var dots: [(x: Double, y: Double, radius: Double)] = []
            for piece in pieces {
                let xs = piece.map { $0 % width }, ys = piece.map { $0 / width }
                guard let left = xs.min(), let right = xs.max(), let top = ys.min(), let bottom = ys.max() else { continue }
                let wide = right - left + 1, tall = bottom - top + 1
                // A disk fills π/4 of its box, and a square all of it.
                let isRound = (0.68...0.9).contains(Double(piece.count) / Double(wide * tall))
                    && max(wide, tall) < 2 * min(wide, tall)
                // Among others, or alone and a full stop's shape.
                guard isRound, pieces.count > 1 ? max(wide, tall) < side / 3 : piece.count > side * side / 2 else { continue }
                dots.append((Double(left + right) / 2, Double(top + bottom) / 2, Double(min(wide, tall)) / 2))
                for pixel in piece { ink[pixel] = false }
            }
            return dots
        }

        /// The eight pixels around one, clockwise from above.
        private func ring(around pixel: Int) -> [Int] {
            [pixel - width, pixel - width + 1, pixel + 1, pixel + width + 1,
             pixel + width, pixel + width - 1, pixel - 1, pixel - width - 1]
        }

        /// Zhang–Suen thinning. Returns how many passes it took: about half
        /// the thickness of the thickest part.
        mutating func thin() -> Int {
            var passes = 0
            while true {
                var changed = false
                for phase in 0..<2 {
                    var removed: [Int] = []
                    for pixel in ink.indices where ink[pixel] {
                        let around = ring(around: pixel).map { ink[$0] }
                        guard (2...6).contains(around.lazy.filter { $0 }.count) else { continue }
                        guard (0..<8).lazy.filter({ !around[$0] && around[($0 + 1) % 8] }).count == 1 else { continue }
                        let (up, right, down, left) = (around[0], around[2], around[4], around[6])
                        if phase == 0
                            ? !(up && right && down) && !(right && down && left)
                            : !(up && right && left) && !(up && down && left) {
                            removed.append(pixel)
                        }
                    }
                    for pixel in removed { ink[pixel] = false }
                    changed = changed || !removed.isEmpty
                }
                if !changed { break }
                passes += 1
            }
            // Steps in a slanted line are two pixels thick at the corner,
            // which would read as a fork.
            for pixel in ink.indices where ink[pixel] {
                let around = ring(around: pixel).map { ink[$0] }
                for corner in stride(from: 0, to: 8, by: 2)
                where around[corner] && around[(corner + 2) % 8]
                    && !around[(corner + 4) % 8] && !around[(corner + 5) % 8] && !around[(corner + 6) % 8] {
                    ink[pixel] = false
                    break
                }
            }
            return passes
        }

        /// The lines as runs of pixels, each from a fork or an end to the next.
        /// A run shorter than `shortestSpur` that leads nowhere is where a
        /// corner or a serif was, not a stroke, and is left out.
        func trace(shortestSpur: Int) -> [[Int]] {
            var ink = ink
            func neighbors(_ pixel: Int) -> [Int] { ring(around: pixel).filter { ink[$0] } }
            func runs() -> [[Int]] {
                let nodes = Set(ink.indices.filter { ink[$0] && neighbors($0).count != 2 })
                var walked = Set<[Int]>()
                var visited = Set<Int>()
                var result: [[Int]] = []
                func walk(from start: Int, to next: Int) {
                    var run = [start, next]
                    while !nodes.contains(run[run.count - 1]) {
                        guard let onward = neighbors(run[run.count - 1]).first(where: { $0 != run[run.count - 2] }),
                              onward != start || nodes.contains(start) else {
                            run.append(start)
                            break
                        }
                        run.append(onward)
                        if onward == start { break }
                    }
                    visited.formUnion(run)
                    walked.insert([run[run.count - 1], run[run.count - 2]])
                    result.append(run)
                }
                for node in nodes.sorted() {
                    visited.insert(node)
                    for next in neighbors(node) where !walked.contains([node, next]) { walk(from: node, to: next) }
                }
                // What no fork or end leads to is a loop.
                for pixel in ink.indices where ink[pixel] && !visited.contains(pixel) {
                    if let next = neighbors(pixel).first { walk(from: pixel, to: next) }
                }
                return result
            }

            let isFork: (Int) -> Bool = { neighbors($0).count > 2 }
            // Shortest first, looking again after each: taking a spur off
            // joins the two lines it forked from.
            while let spur = runs()
                .filter({ $0.count <= shortestSpur && isFork($0[0]) != isFork($0[$0.count - 1]) })
                .min(by: { $0.count < $1.count }) {
                for pixel in spur where !isFork(pixel) { ink[pixel] = false }
                if spur.allSatisfy({ ink[$0] }) { break }
            }
            let found = runs()
            // Between two forks a pixel apart there is nothing to draw.
            let drawn = found.filter { $0.count > 3 }
            return drawn.isEmpty ? found : drawn
        }
    }
}
