// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation

/// An equation as Typst sets it: the outline of each character and line.
public struct EquationLayout: Equatable, Sendable {
    public struct Item: Equatable, @unchecked Sendable {
        /// The characters it stands for, or nothing for a line.
        public var text: String
        /// In points from the page's top left corner, y down. Never mutated.
        public var path: CGPath
        /// How thick to stroke the path, or 0 to fill it.
        public var stroke: CGFloat
    }

    public var size: CGSize
    public var items: [Item]

    /// Everything as one shape to fill.
    public var outline: CGPath {
        let result = CGMutablePath()
        for item in items {
            result.addPath(item.stroke > 0
                ? item.path.copy(strokingWithWidth: item.stroke, lineCap: .butt, lineJoin: .miter, miterLimit: 10)
                : item.path)
        }
        return result
    }
}

/// Writes a typeset equation out as pen strokes, which can then be rubbed out
/// and added to like any others.
///
/// Letters, digits and Greek are Hershey's single-line ones. Everything else
/// is the character Typst set, thinned to a line, so there is no symbol it
/// can't write and a stretched brace is as tall as it should be. Each takes
/// the place and size of the printed one, a little unevenly, as a hand would.
public enum EquationHandwriting {
    /// The strokes for `layout`, in its coordinates. The same layout always
    /// gives the same strokes. `emSize` is the size it was set at.
    public static func strokes(for layout: EquationLayout, emSize: CGFloat) -> [SymbolSketchMatcher.Stroke] {
        var cache: [String: [[CGPoint]]] = [:]
        return layout.items.enumerated().flatMap { index, item -> [SymbolSketchMatcher.Stroke] in
            var hand = Hand(seed: UInt64(index), emSize: emSize)
            if item.text.isEmpty { return line(item, hand: &hand, emSize: emSize) }
            let box = item.path.boundingBoxOfPath
            guard !box.isNull, box.width > 0 || box.height > 0 else { return [] }
            let letter = Letter(item.text)
            let strokes: [[CGPoint]]
            if let letter, let shape = shape(of: letter) {
                strokes = fit(shape, to: box, penWidth: emSize * 0.05)
            } else {
                // The same symbol at the same size has the same lines.
                let key = "\(item.text) \(Int(box.width * 20)) \(Int(box.height * 20))"
                let lines = cache[key] ?? GlyphCenterline.strokes(of: item.path).map { stroke in
                    stroke.map { CGPoint(x: $0.x - box.minX, y: $0.y - box.minY) }
                }
                cache[key] = lines
                strokes = lines.map { stroke in stroke.map { CGPoint(x: $0.x + box.minX, y: $0.y + box.minY) } }
            }
            let written = hand.write(strokes, in: box)
            // Bold is gone over twice, side by side.
            guard letter?.isBold == true else { return written }
            return written + written.map { stroke in stroke.map { CGPoint(x: $0.x + emSize * 0.05, y: $0.y) } }
        }
    }

    // MARK: Lines

    private static func line(_ item: EquationLayout.Item, hand: inout Hand, emSize: CGFloat) -> [[CGPoint]] {
        let box = item.path.boundingBoxOfPath
        guard !box.isNull else { return [] }
        // A fraction's line can also come as a thin filled box.
        if item.stroke == 0, min(box.width, box.height) < emSize * 0.15 {
            let ends = box.width > box.height
                ? [CGPoint(x: box.minX, y: box.midY), CGPoint(x: box.maxX, y: box.midY)]
                : [CGPoint(x: box.midX, y: box.minY), CGPoint(x: box.midX, y: box.maxY)]
            return hand.write([ends], in: box)
        }
        var strokes: [[CGPoint]] = []
        item.path.flattened(threshold: 0.2).applyWithBlock { pointer in
            let element = pointer.pointee
            switch element.type {
            case .moveToPoint: strokes.append([element.points[0]])
            case .addLineToPoint: strokes[strokes.count - 1].append(element.points[0])
            case .closeSubpath: strokes.last?.first.map { strokes[strokes.count - 1].append($0) }
            default: break
            }
        }
        return hand.write(strokes.filter { $0.count > 1 }, in: box)
    }

    // MARK: Letters

    /// A letter or digit, apart from the style a math font has it in.
    struct Letter: Equatable {
        var character: Character
        var isItalic = false
        var isBold = false
        var isScript = false

        /// Nil for what isn't one, and for the styles whose shape says what
        /// they are: blackboard bold and Fraktur.
        init?(_ text: String) {
            guard text.unicodeScalars.count == 1, let scalar = text.unicodeScalars.first else { return nil }
            let value = scalar.value
            func latin(_ index: UInt32) -> Character {
                Character(Unicode.Scalar(UInt8(index < 26 ? 0x41 + index : 0x61 + index - 26)))
            }
            switch value {
            case 0x1D400...0x1D6A3:
                character = latin((value - 0x1D400) % 52)
                // Bold, italic, bold italic, script, bold script, Fraktur,
                // blackboard bold, bold Fraktur, four sans serifs, monospaced.
                switch (value - 0x1D400) / 52 {
                case 0, 9: isBold = true
                case 1, 10: isItalic = true
                case 2, 11: (isBold, isItalic) = (true, true)
                case 3: isScript = true
                case 4: (isBold, isScript) = (true, true)
                case 5, 6, 7: return nil
                default: break
                }
                // Leaning, an l is nearly a slash, so it is written in script.
                if isItalic, character == "l" { character = "ℓ" }
            case 0x1D6A8...0x1D7C9:
                let index = Int((value - 0x1D6A8) % 58)
                let letters = Array("ΑΒΓΔΕΖΗΘΙΚΛΜΝΞΟΠΡΘΣΤΥΦΧΨΩ∇αβγδεζηθικλμνξοπρςστυφχψω∂ϵϑϰϕϱϖ")
                character = letters[index]
                let style = (value - 0x1D6A8) / 58
                // Hershey's small Greek already leans.
                isItalic = [1, 2, 4].contains(style) && index < 25
                isBold = style != 1
            case 0x1D7CE...0x1D7FF:
                let style = (value - 0x1D7CE) / 10
                guard style != 1 else { return nil }
                character = Character(Unicode.Scalar(UInt8(0x30 + (value - 0x1D7CE) % 10)))
                isBold = style == 0 || style == 3
            case 0x210E:
                (character, isItalic) = ("h", true)
            default:
                // The script letters Unicode had before the rest.
                let script: [Unicode.Scalar: Character] = [
                    "ℬ": "B", "ℰ": "E", "ℱ": "F", "ℋ": "H", "ℐ": "I", "ℒ": "L", "ℳ": "M", "ℛ": "R",
                    "ℯ": "e", "ℊ": "g", "ℴ": "o",
                ]
                if let letter = script[scalar] {
                    (character, isScript) = (letter, true)
                } else {
                    character = Character(scalar)
                }
            }
        }
    }

    private static func shape(of letter: Letter) -> [[CGPoint]]? {
        guard let code = (letter.isScript ? HersheyGlyphs.script : HersheyGlyphs.plain)[letter.character] else { return nil }
        let origin = Int(UInt8(ascii: "R"))
        let slant = letter.isItalic && letter.character != "ℓ" ? 0.2 : 0
        return code.utf8.dropFirst(2).split(separator: UInt8(ascii: " ")).map { stroke in
            let values = stroke.map { Double(Int($0) - origin) }
            return stride(from: 0, to: values.count - 1, by: 2).map {
                CGPoint(x: values[$0] - slant * values[$0 + 1], y: values[$0 + 1])
            }
        }
    }

    /// Moves and scales strokes to fill the box of the printed letter, less
    /// the pen's own width, keeping near to the proportions they had.
    private static func fit(_ strokes: [[CGPoint]], to box: CGRect, penWidth: CGFloat) -> [[CGPoint]] {
        let points = strokes.joined()
        guard let left = points.map(\.x).min(), let right = points.map(\.x).max(),
              let top = points.map(\.y).min(), let bottom = points.map(\.y).max() else { return strokes }
        let target = box.insetBy(dx: min(penWidth, box.width) / 2, dy: min(penWidth, box.height) / 2)
        let tall = target.height / max(bottom - top, 1)
        let wide = right - left > 1 ? max(0.8 * tall, min(1.25 * tall, target.width / (right - left))) : tall
        return strokes.map { stroke in
            stroke.map {
                CGPoint(
                    x: target.midX + ($0.x - (left + right) / 2) * wide,
                    y: target.midY + ($0.y - (top + bottom) / 2) * tall
                )
            }
        }
    }

    // MARK: Unevenness

    /// Rounds strokes off and sets them slightly askew.
    private struct Hand {
        private var state: UInt64
        private let emSize: CGFloat

        init(seed: UInt64, emSize: CGFloat) {
            state = seed &* 0x9E37_79B9_7F4A_7C15 &+ 0x1234_5678
            self.emSize = emSize
        }

        /// -1...1, by SplitMix64.
        private mutating func next() -> CGFloat {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            value ^= value >> 31
            return CGFloat(value >> 11) / CGFloat(1 << 52) - 1
        }

        mutating func write(_ strokes: [[CGPoint]], in box: CGRect) -> [[CGPoint]] {
            // A long line leans less, or its end would stray.
            let length = max(box.width, box.height, 1)
            let turn = next() * min(0.05, 0.03 * emSize / length)
            let (sine, cosine) = (sin(turn), cos(turn))
            let stretch = 1 + next() * min(0.04, 0.03 * emSize / length)
            let shift = CGPoint(x: next() * emSize * 0.015, y: next() * emSize * 0.02)
            let phase = (next() * .pi, next() * .pi)
            let sway = emSize * 0.012
            return strokes.map { stroke in
                Self.rounded(stroke, step: emSize * 0.07).map { point in
                    let x = (point.x - box.midX) * stretch, y = (point.y - box.midY) * stretch
                    // Slow enough to bend a stroke rather than roughen it.
                    let along = (x + y) / emSize * 4
                    return CGPoint(
                        x: box.midX + x * cosine - y * sine + shift.x + sway * sin(along + phase.0),
                        y: box.midY + x * sine + y * cosine + shift.y + sway * cos(along * 0.8 + phase.1)
                    )
                }
            }
        }

        /// A curve through the points, but for its corners, which stay sharp.
        private static func rounded(_ stroke: [CGPoint], step: CGFloat) -> [CGPoint] {
            guard stroke.count > 1 else { return stroke }
            func direction(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
                let length = max(hypot(b.x - a.x, b.y - a.y), 1e-6)
                return CGPoint(x: (b.x - a.x) / length, y: (b.y - a.y) / length)
            }
            let isClosed = stroke.count > 3 && stroke[0] == stroke[stroke.count - 1]
            // The way the pen is going at each point, or nil at a corner.
            let tangents: [CGPoint?] = stroke.indices.map { index in
                let isEnd = index == 0 || index == stroke.count - 1
                if isEnd, !isClosed { return nil }
                let before = isEnd ? stroke[stroke.count - 2] : stroke[index - 1]
                let after = isEnd ? stroke[1] : stroke[index + 1]
                let coming = direction(before, stroke[index]), going = direction(stroke[index], after)
                guard coming.x * going.x + coming.y * going.y > 0.6 else { return nil }
                return direction(.zero, CGPoint(x: coming.x + going.x, y: coming.y + going.y))
            }
            var result = [stroke[0]]
            for index in 1..<stroke.count {
                let (from, to) = (stroke[index - 1], stroke[index])
                let length = hypot(to.x - from.x, to.y - from.y)
                let straight = direction(from, to)
                let leaving = tangents[index - 1] ?? straight, arriving = tangents[index] ?? straight
                let count = max(1, Int((length / max(step, 0.1)).rounded(.up)))
                for part in 1...count {
                    // Cubic Hermite.
                    let t = CGFloat(part) / CGFloat(count), t2 = t * t, t3 = t2 * t
                    let a = 2 * t3 - 3 * t2 + 1, b = t3 - 2 * t2 + t, c = -2 * t3 + 3 * t2, d = t3 - t2
                    result.append(CGPoint(
                        x: a * from.x + b * length * leaving.x + c * to.x + d * length * arriving.x,
                        y: a * from.y + b * length * leaving.y + c * to.y + d * length * arriving.y
                    ))
                }
            }
            return result
        }
    }
}
