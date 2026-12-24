#!/usr/bin/env swift
// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0
//
// Writes Resources/Symbols/symbols.json: every symbol Typst names, with the
// shape Draw Symbol compares a sketch to and the outline it is listed with.
//
// The names come from `codex`, the crate Typst takes them from, and the shapes
// from New Computer Modern Math, the font Typst sets equations in. Both are
// read from cargo's registry, where building the app has already put them, at
// the versions Vendor/typst is locked to. Run it with `make symbols` after
// moving that submodule; the result is checked in, so builds never need it.
//
//     make symbols
//
// It is compiled with the files of TypesetCore that measure sketches in the
// app, and takes other paths as arguments: [font.otf] [output.json]

import CoreGraphics
import CoreText
import Foundation

// MARK: Inputs

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

/// The version of `crate` in Vendor/typst's lock file.
func lockedVersion(of crate: String) -> String {
    let lock = (try? String(contentsOf: root.appending(path: "Vendor/typst/Cargo.lock"), encoding: .utf8)) ?? ""
    let lines = lock.components(separatedBy: "\n")
    guard let index = lines.firstIndex(of: "name = \"\(crate)\""), index + 1 < lines.count,
          let version = lines[index + 1].split(separator: "\"").dropFirst().first else {
        fail("\(crate) is not in Vendor/typst/Cargo.lock; run this from the repository root")
    }
    return String(version)
}

func crateDirectory(_ crate: String) -> URL {
    let sources = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cargo/registry/src")
    let folder = "\(crate)-\(lockedVersion(of: crate))"
    let registries = (try? FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)) ?? []
    guard let found = registries.map({ $0.appending(path: folder) })
        .first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
        fail("\(folder) is not in cargo's registry; build the app once first")
    }
    return found
}

let arguments = Array(CommandLine.arguments.dropFirst())
let fontURL = arguments.first.map { URL(fileURLWithPath: $0) }
    ?? crateDirectory("typst-assets").appending(path: "files/fonts/NewCMMath-Regular.otf")
let outputURL = arguments.dropFirst().first.map { URL(fileURLWithPath: $0) }
    ?? root.appending(path: "Resources/Symbols/symbols.json")

guard let descriptor = (CTFontManagerCreateFontDescriptorsFromURL(fontURL as CFURL) as? [CTFontDescriptor])?.first else {
    fail("no font at \(fontURL.path)")
}
let font = CTFontCreateWithFontDescriptor(descriptor, 1000, nil)

// MARK: Names

struct Entry {
    var name: String
    var text: String
    /// In a section of the list few people sketch from.
    var isRare: Bool
}

/// Sections of `sym.txt`, by the comments that head them, whose symbols come
/// up when looking for something else: Saturn's for an h-bar, say.
let rareSections: Set<String> = [
    "Astronomical.", "Currency.", "Music.", "Miscellany.", "Keyboard labels.", "Lowercase Cyrillic.", "Uppercase Cyrillic.",
]

func decode(_ value: String) -> String {
    var result = ""
    var rest = Substring(value)
    while let character = rest.first {
        if rest.hasPrefix("\\u{"), let end = rest.firstIndex(of: "}") {
            let code = rest[rest.index(rest.startIndex, offsetBy: 3)..<end]
            result.unicodeScalars.append(Unicode.Scalar(UInt32(code, radix: 16)!)!)
            rest = rest[rest.index(after: end)...]
        } else if rest.hasPrefix("\\vs{"), let end = rest.firstIndex(of: "}") {
            // Of the variation selectors only the numbered ones change the
            // shape; `text` just asks for something other than an emoji.
            if let number = UInt32(rest[rest.index(rest.startIndex, offsetBy: 4)..<end]) {
                result.unicodeScalars.append(Unicode.Scalar(0xFE00 + number - 1)!)
            }
            rest = rest[rest.index(after: end)...]
        } else {
            result.append(character)
            rest = rest.dropFirst()
        }
    }
    return result
}

/// Every symbol in `sym.txt` that has a shape and isn't deprecated.
func readEntries() -> [Entry] {
    let url = crateDirectory("codex").appending(path: "src/modules/sym.txt")
    guard let source = try? String(contentsOf: url, encoding: .utf8) else { fail("cannot read \(url.path)") }
    var entries: [Entry] = []
    var modules: [String] = []
    var symbol = ""
    var isDeprecated = false
    var isSymbolDeprecated = false
    var section = ""
    for rawLine in source.components(separatedBy: "\n") {
        // A heading, not the note a section may go on to.
        if rawLine.hasPrefix("// "), rawLine.hasSuffix("."), rawLine.count < 60 {
            section = String(rawLine.dropFirst(3))
        }
        let line = (rawLine.range(of: "//").map { String(rawLine[..<$0.lowerBound]) } ?? rawLine)
            .trimmingCharacters(in: .whitespaces)
        if line.isEmpty { continue }
        if line.hasPrefix("@deprecated:") { isDeprecated = true; continue }
        if line == "}" { modules.removeLast(); continue }
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        if parts.count == 2, parts[1] == "{" { modules.append(parts[0]); isDeprecated = false; continue }
        let isVariant = parts[0].hasPrefix(".")
        if !isVariant {
            symbol = parts[0]
            isSymbolDeprecated = isDeprecated
        }
        defer { isDeprecated = false }
        guard parts.count == 2, !isDeprecated, !isSymbolDeprecated, modules != ["control"] else { continue }
        let name = (modules + [symbol]).joined(separator: ".") + (isVariant ? parts[0] : "")
        entries.append(Entry(
            name: name, text: decode(parts[1]), isRare: rareSections.contains(section) || !modules.isEmpty
        ))
    }
    return entries
}

/// Symbols people look up, which win a near tie against the obscure ones that
/// resemble them.
let common = Set("""
    alpha beta gamma delta epsilon epsilon.alt zeta eta theta theta.alt iota kappa lambda mu nu xi pi rho \
    sigma sigma.alt tau upsilon phi phi.alt chi psi omega Gamma Delta Theta Lambda Xi Pi Sigma Upsilon Phi Psi Omega \
    plus.minus minus.plus times div dot.op ast.op star.op compose times.o plus.o dot.o plus.square \
    eq.not equiv approx tilde.op tilde.eq tilde.equiv prop lt.eq gt.eq lt.double gt.double lt.eq.slant gt.eq.slant \
    prec succ prec.eq succ.eq eq.def colon.eq \
    in in.not in.rev subset supset subset.eq supset.eq subset.neq union inter union.sq inter.sq union.big inter.big \
    without emptyset forall exists exists.not not and or xor top bot tack.r tack.l tack.rr models therefore because \
    sum product product.co integral integral.double integral.triple integral.cont partial nabla infinity \
    arrow.r arrow.l arrow.t arrow.b arrow.l.r arrow.t.b arrow.r.long arrow.l.long arrow.r.bar arrow.r.double \
    arrow.l.double arrow.l.r.double arrow.t.double arrow.b.double arrow.r.hook arrow.r.twohead arrow.r.tail \
    arrow.r.squiggly arrow.tr arrow.br arrow.tl arrow.bl arrow.cw arrow.ccw harpoon.rt harpoon.lt \
    harpoons.rtlb arrows.rl arrow.l.r.double.long arrow.r.double.long arrow.l.r.long \
    chevron.l chevron.r floor.l floor.r ceil.l ceil.r bracket.l.stroked bracket.r.stroked bar.v.double divides \
    divides.not parallel perp angle angle.arc angle.right triangle.stroked.t square.stroked \
    circle.stroked diamond.stroked star.stroked star.filled \
    aleph beth ell planck Re Im pee dagger dagger.double degree prime section pilcrow copyright trademark \
    NN ZZ QQ RR CC HH PP EE FF AA dots.h dots.h.c dots.v dots.down ballot.check checkmark crossmark qed \
    lozenge.stroked wreath bowtie.stroked smash convolve hash natural flat sharp euro pound yen
    """.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init))

/// What Typst draws in an equation, where a lowercase Greek letter is italic
/// and the Hebrew ones are their upright letterlike twins.
func mathText(_ text: String) -> String {
    guard text.unicodeScalars.count == 1, let scalar = text.unicodeScalars.first else { return text }
    let italic: UInt32? = switch scalar {
    case "α"..."ω": 0x1D6FC + scalar.value - 0x3B1
    case "ϵ": 0x1D716
    case "ϑ": 0x1D717
    case "ϰ": 0x1D718
    case "ϕ": 0x1D719
    case "ϱ": 0x1D71A
    case "ϖ": 0x1D71B
    case "א"..."ד": 0x2135 + scalar.value - 0x5D0
    default: nil
    }
    return italic.map { String(Unicode.Scalar($0)!) } ?? text
}

/// The outline of `text`, y up. Characters the math font lacks come from
/// whichever font the system substitutes, as they do in Typst.
func outline(of text: String) -> CGPath? {
    let string = NSAttributedString(string: text, attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
    ])
    let result = CGMutablePath()
    for run in CTLineGetGlyphRuns(CTLineCreateWithAttributedString(string)) as! [CTRun] {
        let attributes = CTRunGetAttributes(run) as! [CFString: Any]
        let runFont = attributes[kCTFontAttributeName] as! CTFont
        for index in 0..<CTRunGetGlyphCount(run) {
            var glyph = CGGlyph()
            var position = CGPoint.zero
            CTRunGetGlyphs(run, CFRange(location: index, length: 1), &glyph)
            CTRunGetPositions(run, CFRange(location: index, length: 1), &position)
            var transform = CGAffineTransform(translationX: position.x, y: position.y)
            if glyph != 0, let path = CTFontCreatePathForGlyph(runFont, glyph, &transform) { result.addPath(path) }
        }
    }
    return result.isEmpty || result.boundingBoxOfPath.isEmpty ? nil : result
}

// MARK: Shapes

/// The longer side of a glyph as it is thinned, in pixels.
let side = 112
let margin = 3
let grid = side + 2 * margin
/// Points kept of each shape.
let pointCount = 64
/// Marks a point with no direction: a dot, or the inside of a filled shape.
let noDirection: UInt8 = 255

struct Pixel { var x: Int; var y: Int }

/// The glyph's ink, y down, as a grid of flags.
@Sendable func rasterize(_ path: CGPath) -> [Bool] {
    let box = path.boundingBoxOfPath
    let scale = CGFloat(side) / max(box.width, box.height)
    var bytes = [UInt8](repeating: 0, count: grid * grid)
    bytes.withUnsafeMutableBytes { buffer in
        let context = CGContext(
            data: buffer.baseAddress, width: grid, height: grid, bitsPerComponent: 8, bytesPerRow: grid,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!
        context.translateBy(x: CGFloat(grid) / 2, y: CGFloat(grid) / 2)
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -box.midX, y: -box.midY)
        context.setFillColor(gray: 1, alpha: 1)
        context.addPath(path)
        context.fillPath()
    }
    return bytes.map { $0 > 110 }
}

/// Zhang–Suen thinning: peels the ink down to lines a pixel wide. Also says
/// how many passes that took, about half the thickness of the thickest part.
@Sendable func thin(_ ink: [Bool]) -> (lines: [Bool], passes: Int) {
    var ink = ink
    var passes = 0
    while true {
        var changed = false
        for phase in 0..<2 {
            var removed: [Int] = []
            for y in 1..<(grid - 1) {
                for x in 1..<(grid - 1) where ink[y * grid + x] {
                    let i = y * grid + x
                    let ring = [
                        ink[i - grid], ink[i - grid + 1], ink[i + 1], ink[i + grid + 1],
                        ink[i + grid], ink[i + grid - 1], ink[i - 1], ink[i - grid - 1],
                    ]
                    let count = ring.lazy.filter { $0 }.count
                    guard (2...6).contains(count) else { continue }
                    guard (0..<8).lazy.filter({ !ring[$0] && ring[($0 + 1) % 8] }).count == 1 else { continue }
                    let (n, e, s, w) = (ring[0], ring[2], ring[4], ring[6])
                    if phase == 0 ? (!(n && e && s) && !(e && s && w)) : (!(n && e && w) && !(n && s && w)) {
                        removed.append(i)
                    }
                }
            }
            for i in removed { ink[i] = false }
            changed = changed || !removed.isEmpty
        }
        if !changed { return (ink, passes) }
        passes += 1
    }
}

/// `count` of the pixels, spread evenly: each the farthest from those before.
@Sendable func spread(_ pixels: [Pixel], count: Int) -> [Pixel] {
    guard count > 0 else { return [] }
    guard pixels.count > count else { return pixels }
    var chosen = [pixels[0]]
    var distance = [Int](repeating: .max, count: pixels.count)
    while chosen.count < count {
        let last = chosen[chosen.count - 1]
        var farthest = 0
        for (i, pixel) in pixels.enumerated() {
            let dx = pixel.x - last.x, dy = pixel.y - last.y
            distance[i] = min(distance[i], dx * dx + dy * dy)
            if distance[i] > distance[farthest] { farthest = i }
        }
        chosen.append(pixels[farthest])
    }
    return chosen
}

/// The direction of the line through `pixel`, 0..<180° over 0..<180, from the
/// spread of the pixels around it.
@Sendable func direction(at pixel: Pixel, in lines: [Bool]) -> UInt8 {
    let radius = 6
    var points: [(Double, Double)] = []
    // Only pixels joined to this one: a neighboring line is not part of it.
    var seen: Set<Int> = [pixel.y * grid + pixel.x]
    var queue = [pixel]
    while let next = queue.popLast() {
        points.append((Double(next.x), Double(next.y)))
        for dy in -1...1 {
            for dx in -1...1 {
                let x = next.x + dx, y = next.y + dy
                guard abs(x - pixel.x) <= radius, abs(y - pixel.y) <= radius,
                      x >= 0, y >= 0, x < grid, y < grid, lines[y * grid + x],
                      seen.insert(y * grid + x).inserted else { continue }
                queue.append(Pixel(x: x, y: y))
            }
        }
    }
    guard points.count >= 4 else { return noDirection }
    let mx = points.map(\.0).reduce(0, +) / Double(points.count)
    let my = points.map(\.1).reduce(0, +) / Double(points.count)
    var xx = 0.0, yy = 0.0, xy = 0.0
    for (x, y) in points {
        xx += (x - mx) * (x - mx); yy += (y - my) * (y - my); xy += (x - mx) * (y - my)
    }
    // Where lines cross or turn sharply there is no one direction.
    let spreadness = ((xx - yy) * (xx - yy) + 4 * xy * xy).squareRoot() / max(xx + yy, 1e-9)
    guard spreadness > 0.5 else { return noDirection }
    var degrees = 0.5 * atan2(2 * xy, xx - yy) * 180 / .pi
    if degrees < 0 { degrees += 180 }
    return UInt8(min(179, degrees.rounded(.down)))
}

/// The separate pieces of the ink that are round and small: the dots of `…`
/// and `÷`, by their centers. Thinning would leave nothing of them.
@Sendable func dots(in ink: [Bool]) -> (centers: [Pixel], pixels: Set<Int>) {
    var seen = [Bool](repeating: false, count: ink.count)
    var centers: [Pixel] = []
    var pixels: Set<Int> = []
    for start in ink.indices where ink[start] && !seen[start] {
        var piece = [start]
        seen[start] = true
        var next = 0
        while next < piece.count {
            let i = piece[next]
            next += 1
            for neighbor in [i - 1, i + 1, i - grid, i + grid] where ink[neighbor] && !seen[neighbor] {
                seen[neighbor] = true
                piece.append(neighbor)
            }
        }
        let xs = piece.map { $0 % grid }, ys = piece.map { $0 / grid }
        let width = xs.max()! - xs.min()! + 1, height = ys.max()! - ys.min()! + 1
        let isRound = Double(piece.count) > 0.6 * Double(width * height)
            && max(width, height) < 2 * min(width, height)
        if isRound, max(width, height) < side / 3 {
            centers.append(Pixel(x: xs.min()! + width / 2, y: ys.min()! + height / 2))
            pixels.formUnion(piece)
        }
    }
    return (centers, pixels)
}

/// Points a dot counts for. Matches `SymbolSketchMatcher`.
let pointsPerDot = 4

/// x, y and direction of each point, as bytes. The longer side of the shape
/// spans 0...250 and the shorter is centered on 125.
func shape(of path: CGPath) -> (points: Data, topology: StrokeTopology?) {
    // A mark this small is a dot however it is drawn: one point.
    let box = path.boundingBoxOfPath
    if max(box.width, box.height) < 200, max(box.width, box.height) < 1.5 * min(box.width, box.height) {
        return (Data([125, 125, noDirection]), StrokeTopology(gaps: [], holes: []))
    }
    var ink = rasterize(path)
    let (centers, dotPixels) = dots(in: ink)
    for i in dotPixels { ink[i] = false }
    let (lines, passes) = thin(ink)
    // Thinned, a filled shape is a dot or a cross. Someone sketching one
    // fills it in, so it is compared by its area instead.
    let isFilled = passes > side / 8
    let source = isFilled ? ink : lines
    var pixels: [Pixel] = []
    for y in 0..<grid { for x in 0..<grid where source[y * grid + x] { pixels.append(Pixel(x: x, y: y)) } }
    var bytes = Data()
    let dotPoints = centers.flatMap { Array(repeating: $0, count: pointsPerDot) }
    for (index, pixel) in (dotPoints + spread(pixels, count: pointCount - dotPoints.count)).enumerated() {
        for value in [pixel.x, pixel.y] {
            let unit = (Double(value) + 0.5 - Double(margin)) / Double(side)
            bytes.append(UInt8(max(0, min(250, (unit * 250).rounded()))))
        }
        bytes.append(isFilled || index < dotPoints.count ? noDirection : direction(at: pixel, in: lines))
    }
    // A filled shape may be sketched as its edge or scribbled over, which
    // hang together quite differently.
    guard !isFilled else { return (bytes, nil) }
    return (bytes, StrokeTopology(points: (centers + pixels).map { pixel in
        func unit(_ value: Int) -> Float { (Float(value) + 0.5 - Float(margin)) / Float(side) - 0.5 }
        return (x: unit(pixel.x), y: unit(pixel.y))
    }))
}

/// The shape as one line from end to end, if that is what it is.
func line(through path: CGPath) -> StrokePath? {
    let box = path.boundingBoxOfPath, extent = max(box.width, box.height)
    return StrokePath(strokes: GlyphCenterline.strokes(of: path).map { stroke in
        stroke.map { CGPoint(x: ($0.x - box.midX) / extent, y: (box.midY - $0.y) / extent) }
    })
}

/// The outline as little-endian Int16s: 0 move, 1 line, 2 quad, 3 cubic or
/// 4 close, then its points in thousandths of an em, y down.
func encode(_ path: CGPath) -> Data {
    var data = Data()
    func put(_ value: Int) { withUnsafeBytes(of: Int16(clamping: value).littleEndian) { data.append(contentsOf: $0) } }
    path.applyWithBlock { pointer in
        let element = pointer.pointee
        let (code, count) = switch element.type {
        case .moveToPoint: (0, 1)
        case .addLineToPoint: (1, 1)
        case .addQuadCurveToPoint: (2, 2)
        case .addCurveToPoint: (3, 3)
        case .closeSubpath: (4, 0)
        @unknown default: (4, 0)
        }
        put(code)
        for i in 0..<count {
            put(Int(element.points[i].x.rounded()))
            put(Int((-element.points[i].y).rounded()))
        }
    }
    return data
}

// MARK: Output

let entries = readEntries()
let names = Set(entries.map(\.name))
for name in common.subtracting(names).sorted() {
    FileHandle.standardError.write(Data("warning: Typst has no symbol named \(name)\n".utf8))
}

let lock = NSLock()
nonisolated(unsafe) var rows = [String?](repeating: nil, count: entries.count)
nonisolated(unsafe) var skipped: [String] = []
DispatchQueue.concurrentPerform(iterations: entries.count) { index in
    let entry = entries[index]
    let path = outline(of: mathText(entry.text))
    // Greek letters are sketched upright as often as italic.
    var outlines = Set([mathText(entry.text), entry.text]).sorted(by: >).compactMap(outline)
    // Print has the letter narrow; by hand it is as round as Θ is.
    if entry.name == "theta", let upright = outline(of: entry.text) {
        var wider = CGAffineTransform(scaleX: 1.5, y: 1)
        upright.copy(using: &wider).map { outlines.append($0) }
    }
    let shapes = outlines.map(shape)
    let row: String? = path.map { path in
        let object: [String: Any] = [
            "name": entry.name,
            "text": entry.text,
            // 0 for the common ones, 2 for the rare, 1 for the rest.
            "rank": common.contains(entry.name) ? 0 : entry.isRare ? 2 : 1,
            "shapes": shapes.map { $0.points.base64EncodedString() },
            // Empty for a filled shape.
            "topologies": shapes.map { ($0.topology?.data ?? Data()).base64EncodedString() },
            // Empty for a shape that isn't one open line.
            "lines": zip(outlines, shapes).map { outline, shape -> String in
                guard let topology = shape.topology, topology.gaps.isEmpty, topology.holes.allSatisfy({ $0 < 0.1 }) else { return "" }
                return line(through: outline)?.data.base64EncodedString() ?? ""
            },
            "outline": encode(path).base64EncodedString(),
        ]
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }
    lock.withLock {
        rows[index] = row
        if row == nil { skipped.append(entry.name) }
    }
}
// One symbol to a line, so a change to the list reads as one in a diff.
let json = "[\n" + rows.compactMap(\.self).joined(separator: ",\n") + "\n]\n"
try! FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try! Data(json.utf8).write(to: outputURL)
print("\(rows.compactMap(\.self).count) symbols, \(json.utf8.count / 1024) KB. No shape: \(skipped.sorted().joined(separator: " "))")
