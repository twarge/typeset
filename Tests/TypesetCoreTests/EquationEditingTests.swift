// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation
import Testing
@testable import TypesetCore

// MARK: Eraser

@Test func eraserCutsAStrokeWhereItPasses() throws {
    let bar = [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0)]
    let left = try #require(StrokeEraser.erase(
        [bar], from: CGPoint(x: 50, y: -20), to: CGPoint(x: 50, y: 20), radius: 5
    ))
    #expect(left.count == 2)
    #expect(abs(left[0].last!.x - 45) < 0.01)
    #expect(abs(left[1].first!.x - 55) < 0.01)
    #expect(left[0].first == bar[0] && left[1].last == bar[1])
}

@Test func eraserLeavesWhatItMisses() throws {
    let near = [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 0)], far = [CGPoint(x: 0, y: 50), CGPoint(x: 10, y: 50)]
    #expect(StrokeEraser.erase([far], from: .zero, to: CGPoint(x: 10, y: 0), radius: 5) == nil)
    #expect(StrokeEraser.erase([near, far], from: .zero, to: CGPoint(x: 10, y: 0), radius: 5) == [far])
}

@Test func eraserTakesOutADot() {
    let dot = [CGPoint(x: 3, y: 3)]
    #expect(StrokeEraser.erase([dot], from: .zero, to: .zero, radius: 5) == [])
    #expect(StrokeEraser.erase([dot], from: .zero, to: .zero, radius: 4) == nil)
}

// MARK: Merging

/// What was written, what the model read in it before and after the change,
/// and what the change makes of it.
@Test(arguments: [
    // Only the change: the rest keeps its spelling.
    ("e^(-x^2/2) <= 1, quad forall x in RR", "e^(- (x^2)/2) lt.eq 1, forall x in bb( R )",
     "e^(- (x^2)/2) < 1, forall x in bb( R )", "e^(-x^2/2) < 1, quad forall x in RR"),
    // Inside something the model doesn't see.
    ("nabla times bold(E) = 0", "nabla times E = 0", "nabla times H = 0", "nabla times bold(H) = 0"),
    // Misread the same way both times.
    ("sigma_x sigma_p >= planck/2", "sigma_x sigma_p gt.eq k/2", "sigma_x sigma_p gt.eq k/4", "sigma_x sigma_p >= planck/4"),
    // Added at the end, and taken out of the middle.
    ("arrow(F) = -k arrow(x)", "arrow(F) = - k arrow(x)", "arrow(F) = - k arrow(x) + b", "arrow(F) = -k arrow(x) + b"),
    ("p = gamma m v", "p = gamma m v", "p = m v", "p = m v"),
    // Nothing changed.
    ("a <= b", "a lt.eq b", "a lt.eq b", "a <= b"),
])
func mergeChangesOnlyWhatChanged(source: String, before: String, after: String, expected: String) {
    #expect(MathSourceMerge.merge(source: source, before: before, after: after) == expected)
}

// MARK: Expressions

private func expression(_ selected: String, in text: String) throws -> MathExpression? {
    let range = NSRange(try #require(text.range(of: selected)), in: text)
    return MathExpression(in: text, selection: range)
}

@Test func expressionIsFoundInItsEquation() throws {
    let text = "#let R = 1\nÉtude $ a / (b + c) = d $ end"
    let whole = try #require(try expression("$ a / (b + c) = d $", in: text))
    #expect(whole.source == "a / (b + c) = d")
    #expect((text as NSString).substring(with: whole.range) == whole.source)
    #expect(whole.preamble.contains("#let R = 1"))
    #expect(try expression("end", in: text) == nil)
    #expect(MathExpression(in: text, selection: NSRange(location: 20, length: 0)) == nil)
}

@Test func expressionFollowsEditsAroundIt() throws {
    let text = "One\n\n$ x + y $\n\nend", selected = (text as NSString).range(of: "x + y")
    let expression = try #require(MathExpression(in: text, selection: selected))
    for edited in [
        "One\n$ x + y $\n\n$ x + y $\n\nend", "One\n\n$ x + y $\n$ x + y $\nend", "e\n\n$ x + y $\n\nend",
        "One\n\n$ x + y $", "😀 One\n\n$ x + y $\n\nend", text,
    ] {
        let moved = try #require(expression.following(text, to: edited))
        #expect((edited as NSString).substring(with: moved.range) == "x + y")
    }
    // The one that was selected, not the copy put before it.
    let moved = expression.following(text, to: "One $z$ $x + y$\n\n$ x + y $\n\nend")
    #expect(moved?.range.location == selected.location + 12)
    #expect(expression.following(text, to: "One\n\n$ x + 2 y $\n\nend") == nil)
    #expect(expression.following(text, to: "") == nil)
}

@Test func replacementKeepsAnOperandTogether() throws {
    let operand = try #require(try expression("x", in: "$ x^2 $"))
    #expect(operand.replacement("y") == "y")
    #expect(operand.replacement("a + b") == "(a + b)")
    #expect(operand.replacement("sqrt(a + b)") == "sqrt(a + b)")
    #expect(operand.replacement("(a) + (b)") == "((a) + (b))")
}

// MARK: Handwriting

@Test(arguments: [
    "f(x) = integral_0^oo e^(-lambda t) dif t", "bold(E) times cal(L) <= RR", "mat(a, b; c, d) arrow.r.squiggly aleph",
    "sqrt(x/y) subset.eq hat(psi) dot(q)", "cases(1 &\"if\" x > 0, 0 &\"otherwise\")",
])
func handwritingStaysWithinTheEquation(_ source: String) async throws {
    let layout = try await TypstRenderer().equationLayout(source, emSize: 30)
    #expect(layout.size.width > 0 && layout.size.height > 0)
    let strokes = EquationHandwriting.strokes(for: layout, emSize: 30)
    // Something for every glyph and line, about where it is printed.
    #expect(strokes.count >= layout.items.count)
    let printed = layout.outline.boundingBoxOfPath.insetBy(dx: -4, dy: -4)
    for point in strokes.joined() { #expect(printed.contains(point)) }
    #expect(strokes == EquationHandwriting.strokes(for: layout, emSize: 30))
}

@Test func layoutUsesTheDocumentsDefinitions() async throws {
    let main = "#let grad = $nabla$\n$ grad f $"
    let package = try DocumentPackage(
        files: [PackageFile(path: "main.typ", data: Data(main.utf8))], compileTargetPath: "main.typ"
    )
    let expression = try #require(try expression("grad f", in: main))
    let layout = try await TypstRenderer().equationLayout(
        expression.source, emSize: 30, preamble: expression.preamble, package: package, path: "main.typ"
    )
    #expect(!layout.items.isEmpty)
    await #expect(throws: (any Error).self) {
        try await TypstRenderer().equationLayout(expression.source, emSize: 30)
    }
}
