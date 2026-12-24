// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics

/// Rubs out the parts of strokes that an eraser passes over. What is left of a
/// stroke is still a stroke, or several: nothing is painted over.
public enum StrokeEraser {
    /// Shorter than this, what is left of a cut stroke is a crumb.
    private static let crumb: CGFloat = 1.5

    /// `strokes` after a round eraser has gone straight from `start` to `end`.
    /// Returns nil if it touched nothing.
    public static func erase(
        _ strokes: [SymbolSketchMatcher.Stroke], from start: CGPoint, to end: CGPoint, radius: CGFloat
    ) -> [SymbolSketchMatcher.Stroke]? {
        let reach = CGRect(
            x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y)
        ).insetBy(dx: -radius, dy: -radius)
        var result: [SymbolSketchMatcher.Stroke] = []
        var touched = false
        for stroke in strokes {
            guard touches(stroke, reach), let pieces = cut(stroke, from: start, to: end, radius: radius) else {
                result.append(stroke)
                continue
            }
            touched = true
            result += pieces
        }
        return touched ? result : nil
    }

    private static func touches(_ stroke: SymbolSketchMatcher.Stroke, _ reach: CGRect) -> Bool {
        guard let first = stroke.first else { return false }
        var low = first, high = first
        for point in stroke {
            low = CGPoint(x: min(low.x, point.x), y: min(low.y, point.y))
            high = CGPoint(x: max(high.x, point.x), y: max(high.y, point.y))
        }
        return low.x <= reach.maxX && high.x >= reach.minX && low.y <= reach.maxY && high.y >= reach.minY
    }

    /// What is left of one stroke, or nil if the eraser missed it.
    private static func cut(
        _ stroke: SymbolSketchMatcher.Stroke, from start: CGPoint, to end: CGPoint, radius: CGFloat
    ) -> [SymbolSketchMatcher.Stroke]? {
        func distance(_ point: CGPoint) -> CGFloat { Self.distance(from: point, toLineFrom: start, to: end) }
        guard stroke.count > 1 else {
            return stroke.first.map(distance).map { $0 < radius } == true ? [] : nil
        }
        var pieces: [SymbolSketchMatcher.Stroke] = []
        var piece = distance(stroke[0]) < radius ? [] : [stroke[0]]
        var touched = piece.isEmpty
        for (from, to) in zip(stroke, stroke.dropFirst()) {
            func point(_ t: CGFloat) -> CGPoint {
                CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
            }
            // How far a point moving along a line is from the eraser's path
            // only falls and then rises, so what is under it is one stretch.
            var low: CGFloat = 0, high: CGFloat = 1
            for _ in 0..<40 {
                let a = low + (high - low) / 3, b = high - (high - low) / 3
                if distance(point(a)) < distance(point(b)) { high = b } else { low = a }
            }
            // The ends are often the nearest, and must not be missed.
            let nearest = [0, (low + high) / 2, 1].min { distance(point($0)) < distance(point($1)) }!
            guard distance(point(nearest)) < radius else {
                piece.append(to)
                continue
            }
            touched = true
            func edge(from outside: CGFloat) -> CGFloat {
                var (outside, inside) = (outside, nearest)
                for _ in 0..<24 {
                    let middle = (outside + inside) / 2
                    if distance(point(middle)) < radius { inside = middle } else { outside = middle }
                }
                return outside
            }
            if distance(from) >= radius { piece.append(point(edge(from: 0))) }
            pieces.append(piece)
            piece = distance(to) >= radius ? [point(edge(from: 1)), to] : []
        }
        guard touched else { return nil }
        pieces.append(piece)
        return pieces.filter { length($0) > crumb }
    }

    private static func length(_ stroke: SymbolSketchMatcher.Stroke) -> CGFloat {
        zip(stroke, stroke.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
    }

    private static func distance(from point: CGPoint, toLineFrom start: CGPoint, to end: CGPoint) -> CGFloat {
        let dx = end.x - start.x, dy = end.y - start.y
        let length = dx * dx + dy * dy
        let t = length > 0 ? max(0, min(1, ((point.x - start.x) * dx + (point.y - start.y) * dy) / length)) : 0
        return hypot(point.x - start.x - dx * t, point.y - start.y - dy * t)
    }
}
