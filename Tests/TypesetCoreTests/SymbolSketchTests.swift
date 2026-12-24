// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation
import Testing
@testable import TypesetCore

/// Compiles `body` with the embedded compiler, which throws if it can't.
private func compile(_ body: String) async throws {
    let package = try DocumentPackage(
        files: [PackageFile(path: "main.typ", data: Data(body.utf8))], compileTargetPath: "main.typ"
    )
    _ = try await TypstRenderer().previewPDF(package: package)
}

// MARK: Matching

private func line(_ values: Double...) -> [CGPoint] {
    stride(from: 0, to: values.count, by: 2).map { CGPoint(x: values[$0], y: values[$0 + 1]) }
}

private func ellipse(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> [CGPoint] {
    (0...24).map { step in
        let angle = Double(step) / 12 * .pi
        return CGPoint(x: x + width * cos(angle), y: y + height * sin(angle))
    }
}

/// Sketches as someone would draw them on a canvas 200 points across: not to
/// the font's proportions, and in no particular stroke order.
private let sketches: [(name: String, strokes: [[CGPoint]])] = [
    ("alpha", [line(90, 20, 70, 55, 45, 80, 20, 70, 12, 45, 25, 22, 48, 22, 65, 50, 75, 78, 92, 75)]),
    ("lambda", [line(20, 10, 35, 15, 75, 95), line(48, 45, 15, 96)]),
    ("pi", [line(10, 30, 25, 20, 90, 20), line(38, 22, 32, 60, 20, 85), line(66, 22, 64, 65, 80, 82)]),
    ("infinity", [line(50, 50, 30, 30, 10, 48, 28, 68, 50, 50, 75, 28, 95, 50, 72, 70, 50, 50)]),
    ("integral", [line(70, 12, 55, 8, 45, 30, 42, 90, 35, 125, 18, 120)]),
    ("sum", [line(75, 10, 15, 10, 45, 45, 15, 85, 78, 86)]),
    ("forall", [line(10, 10, 48, 90, 88, 8), line(26, 42, 72, 42)]),
    ("exists", [line(15, 10, 75, 10, 76, 90, 14, 92), line(74, 50, 25, 50)]),
    ("arrow.r", [line(75, 32, 96, 48, 76, 66), line(95, 48, 5, 50)]),
    ("arrow.r.double", [line(5, 42, 85, 42), line(5, 58, 85, 57), line(72, 25, 97, 50, 70, 76)]),
    ("lt.eq", [line(16, 88, 85, 88), line(85, 12, 15, 42, 85, 70)]),
    ("eq.not", [line(10, 38, 90, 38), line(10, 62, 90, 62), line(68, 12, 32, 88)]),
    ("times.o", [ellipse(50, 50, 42, 42), line(22, 22, 78, 78), line(78, 22, 22, 78)]),
    ("subset.eq", [line(88, 10, 45, 10, 15, 28, 14, 50, 45, 68, 88, 68), line(14, 90, 88, 90)]),
    ("emptyset", [ellipse(50, 50, 32, 40), line(82, 5, 18, 96)]),
    ("RR", [line(20, 8, 20, 92), line(32, 8, 32, 92), line(20, 8, 65, 10, 78, 30, 62, 48, 32, 50), line(45, 50, 80, 92)]),
    // Dots alone, and dots with a line.
    ("dots.v", [line(50, 10, 51, 11), line(50, 50, 51, 51), line(50, 90, 51, 91)]),
    ("div", [line(10, 50, 90, 50), line(50, 22, 51, 23), line(50, 78, 51, 79)]),
]

@Test func sketchesFindTheirSymbols() throws {
    let matcher = try #require(SymbolSketchMatcher.bundled)
    for (name, strokes) in sketches {
        let found = matcher.matches(for: strokes, canvasSide: 200, limit: 4).map(\.name)
        #expect(found.contains(name), "\(name) drew \(found)")
    }
}

/// Badly out of proportion: the middle corner of the first Σ is as far right
/// as its ends, which puts its lines about where those of ≡ and ⊇ are.
@Test(arguments: [
    line(1770, 217, 1770, 198, 1740, 201, 1708, 208, 1750, 228, 1795, 256, 1750, 263, 1706, 272, 1728, 282, 1786, 292, 1786, 275),
    line(84, 22, 82, 6, 14, 8, 88, 46, 16, 92, 90, 94, 90, 80),
    line(90, 5, 10, 12, 60, 50, 8, 80, 95, 95),
])
func aLopsidedSigmaIsStillOne(_ stroke: [CGPoint]) throws {
    let matcher = try #require(SymbolSketchMatcher.bundled)
    let whole = matcher.matches(for: [stroke], canvasSide: 200, limit: 2).map(\.name)
    #expect(Set(whole) == ["Sigma", "sum"], "drew \(whole)")
    // However many strokes it took, and whichever way they went.
    let parts = [Array(stroke[4...]).reversed(), Array(stroke[...4])]
    #expect(["Sigma", "sum"].contains(matcher.matches(for: parts, canvasSide: 200, limit: 1).first?.name))
}

@Test func topologyCountsPiecesAndHolesButNotSlips() {
    func topology(_ strokes: [[CGPoint]]) -> StrokeTopology { SymbolSketchMatcher.Sketch(strokes: strokes, dotSize: 1).topology }
    let bars = topology([line(0, 0, 100, 0), line(0, 40, 100, 40), line(0, 80, 100, 80)])
    #expect(bars.gaps.count == 2 && bars.holes.isEmpty)
    let circle = topology([ellipse(50, 50, 50, 50)])
    #expect(circle.gaps.isEmpty && circle.holes.count == 1)
    // Not quite closed, it is much the same; half open, it isn't.
    #expect(circle.difference(from: topology([ellipse(50, 50, 50, 50).dropLast(1)])) < 0.2)
    #expect(circle.difference(from: topology([Array(ellipse(50, 50, 50, 50).prefix(14))])) > 0.7)
    #expect(circle.difference(from: bars) > 2)
    #expect(StrokeTopology(data: bars.data).difference(from: bars) < 0.05)
}

@Test func matchingIgnoresWhereAndHowLargeTheSketchIs() throws {
    let matcher = try #require(SymbolSketchMatcher.bundled)
    let strokes = sketches[0].strokes
    let moved = strokes.map { $0.map { CGPoint(x: $0.x * 1.7 + 300, y: $0.y * 1.7 - 40) } }
    #expect(matcher.matches(for: strokes, canvasSide: 200) == matcher.matches(for: moved, canvasSide: 200))
}

@Test func aTinyMarkIsADotAndNothingIsNothing() throws {
    let matcher = try #require(SymbolSketchMatcher.bundled)
    #expect(matcher.matches(for: [], canvasSide: 200).isEmpty)
    #expect(matcher.matches(for: [[]], canvasSide: 200).isEmpty)
    let dots = matcher.matches(for: [line(50, 50, 53, 52, 51, 54)], canvasSide: 200, limit: 6).map(\.name)
    #expect(dots.contains("dot.op"), "a dot drew \(dots)")
}

@Test func everySymbolNameCompilesAndIsDrawable() async throws {
    let matcher = try #require(SymbolSketchMatcher.bundled)
    #expect(matcher.symbols.count > 1000)
    #expect(matcher.symbols.allSatisfy { !$0.outline.isEmpty })
    // Fails after a Typst update until `make symbols` is run.
    try await compile(matcher.symbols.map { "$ \($0.name) $" }.joined(separator: "\n"))
}

// MARK: Insertion

@Test func symbolsAreInsertedAsTheirSurroundingsRead() throws {
    let matcher = try #require(SymbolSketchMatcher.bundled)
    let alpha = try #require(matcher.symbols.first { $0.name == "alpha" })
    let emptyset = try #require(matcher.symbols.first { $0.name == "emptyset.zero" })
    // `|` marks the caret, or the two ends of the selection.
    func insert(_ symbol: TypstSymbol, into marked: String) -> String {
        let parts = marked.components(separatedBy: "|")
        let text = parts.joined()
        let range = NSRange(
            location: parts[0].utf16.count, length: parts.count > 2 ? parts[1].utf16.count : 0
        )
        let context = TypstInsertionContext(in: text, at: range.location)
        let insertion = TypstInsertion.text(for: symbol, in: text, replacing: range, context: context)
        return (text as NSString).replacingCharacters(in: range, with: insertion)
    }
    #expect(insert(alpha, into: "$|$") == "$alpha$")
    #expect(insert(alpha, into: "$x|y$") == "$x alpha y$")
    #expect(insert(alpha, into: "$2 |+ 1$") == "$2 alpha+ 1$")
    #expect(insert(alpha, into: "$x_|$") == "$x_alpha$")
    #expect(insert(alpha, into: "$|(x)$") == "$alpha (x)$")
    #expect(insert(alpha, into: "$a |beta| c$") == "$a alpha c$")
    #expect(insert(alpha, into: "Größe 😀 $|$") == "Größe 😀 $alpha$")
    #expect(insert(alpha, into: "The | particle") == "The $alpha$ particle")
    #expect(insert(alpha, into: "#let a = \"|\"") == "#let a = \"α\"")
    #expect(insert(emptyset, into: "// |") == "// ∅")
}

@Test func equationsAreInsertedInlineOrAsABlock() {
    func insert(_ equation: String, into text: String) -> String {
        let range = (text as NSString).range(of: "|")
        let context = TypstInsertionContext(in: text.replacing("|", with: ""), at: range.location)
        let clean = text.replacing("|", with: "")
        return TypstInsertion.text(
            forEquation: equation, in: clean, replacing: NSRange(location: range.location, length: 0), context: context
        )
    }
    #expect(insert("a + b", into: "Above\n|\nBelow") == "$ a + b $")
    #expect(insert("a + b", into: "where | holds") == "$a + b$")
    #expect(insert("a + b", into: "$ c = | $") == "a + b")
}

// MARK: LaTeX

private let equations: [(latex: String, typst: String)] = [
    ("x = \\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}", "x = (- b plus.minus sqrt(b^2 - 4 a c))/(2 a)"),
    ("E = mc^2", "E = m c^2"),
    ("$$E = mc^{2}$$", "E = m c^2"),
    ("```latex\n\\[ a_{ij} \\]\n```", "a_(i j)"),
    ("\\sum_{n=1}^{\\infty} \\frac{1}{n^2} = \\frac{\\pi^2}{6}", "sum_(n = 1)^infinity 1/(n^2) = (pi^2)/6"),
    ("\\int_0^1 x^3 \\, dx = \\frac14", "integral_0^1 x^3 dif x = 1/4"),
    ("\\int f(x) \\mathrm{d}x", "integral f(x) dif x"),
    ("abcd x", "a b c d x"),
    ("f'(x) = \\lim_{h \\to 0} \\frac{f(x+h) - f(x)}{h}", "f' (x) = lim_(h arrow.r 0) (f(x + h) - f(x))/h"),
    ("\\sin(\\theta) + \\cos\\theta", "sin(theta) + cos theta"),
    ("\\left( \\frac{a}{b} \\right)^2", "(a/b)^2"),
    ("\\frac{a}{b}^2", "frac(a, b)^2"),
    ("\\sqrt[3]{x, y}", "root(3, x\\, y)"),
    ("\\vec{F} = m \\ddot{x}", "arrow(F) = m dot.double(x)"),
    ("\\forall x \\in \\mathbb{R}", "forall x in RR"),
    ("\\begin{pmatrix} a & b \\\\ c & d \\end{pmatrix}", "mat(delim: \"(\", a, b; c, d)"),
    ("|x| = \\begin{cases} x & \\text{if } x \\geq 0 \\\\ -x & \\text{else} \\end{cases}",
     "| x | = cases(x & \"if \" x gt.eq 0, - x & \"else\")"),
    ("\\begin{aligned} a &= b \\\\ c &= d \\end{aligned}", "a &= b \\\nc &= d"),
    ("\\nabla \\cdot \\mathbf{E} = \\frac{\\rho}{\\varepsilon_0}", "nabla dot.op bold(E) = rho/(epsilon_0)"),
    ("i\\hbar \\frac{\\partial}{\\partial t} \\Psi = \\hat{H} \\Psi", "i planck partial/(partial t) Psi = hat(H) Psi"),
    ("\\binom{n}{k} = 3.14", "binom(n, k) = 3.14"),
    ("\\left\\{ x \\right.", "{x"),
    ("a / b", "a \\/ b"),
    ("x \\not= y", "x eq.not y"),
]

@Test func latexBecomesTypst() throws {
    for (latex, typst) in equations {
        #expect(try LaTeXMathConverter.typst(from: latex) == typst)
    }
}

@Test func aHandwrittenCrossIsALetterUnlessItMultiplies() throws {
    for (latex, typst) in [
        (#"\times = \frac{1}{2}"#, "x = 1/2"),
        (#"y = \times^2"#, "y = x^2"),
        (#"y = 2 + \times"#, "y = 2 + x"),
        (#"3 \times 4"#, "3 times 4"),
        (#"3 \times -4"#, "3 times - 4"),
    ] {
        #expect(try LaTeXMathConverter.typst(fromHandwritten: latex) == typst)
    }
}

@Test func convertedLatexCompiles() async throws {
    for (latex, _) in equations {
        let typst = try LaTeXMathConverter.typst(from: latex)
        await #expect(throws: Never.self, "\(typst)") { try await compile("$ \(typst) $") }
    }
    // Every name a command turns into is one Typst knows.
    try await compile(LaTeXMathConverter.symbols.values.sorted().map { "$ \($0) $" }.joined(separator: "\n"))
}

@Test func latexItCannotTranslateIsAnError() {
    #expect(throws: LaTeXMathConverter.Failure.unknownCommand("foo")) { try LaTeXMathConverter.typst(from: "\\foo{x}") }
    #expect(throws: LaTeXMathConverter.Failure.unbalanced) { try LaTeXMathConverter.typst(from: "\\frac{a}{b") }
    #expect(throws: LaTeXMathConverter.Failure.unbalanced) { try LaTeXMathConverter.typst(from: "a } b") }
    #expect(throws: LaTeXMathConverter.Failure.empty) { try LaTeXMathConverter.typst(from: " $$ $$ ") }
}
