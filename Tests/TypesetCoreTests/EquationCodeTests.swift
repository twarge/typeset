// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation
import Testing
@testable import TypesetCore

@Test(arguments: [
    EquationCode(typst: "x + 1"),
    EquationCode(typst: "a &= b \\\n&= c", preamble: "#let f(x) = $x$\n"),
    EquationCode(typst: "#text(red)[$ y $] < z", preamble: "#import \"a.typ\": b\n$\nq\n$\n"),
])
func equationCodeComesBackFromItsFile(code: EquationCode) {
    #expect(EquationCode(file: code.file) == code)
    #expect(EquationCode(file: code.file.replacing("\n", with: "\r\n")) == code)
}

@Test(arguments: [
    ("x + y", "x + y"),
    ("$x + y$", "x + y"),
    (" $ x + y $\n", "x + y"),
    ("$$x + y$$", "x + y"),
    ("a \\\nb", "a \\\nb"),
    ("\\frac{a}{b}", "a/b"),
    ("\\[ \\alpha \\]", "alpha"),
    // A command that isn't known is left as it is, for the person to see to.
    ("\\nonsense{a}", "\\nonsense{a}"),
])
func pastedTextIsAnEquation(text: String, expected: String) throws {
    let typst = try #require(EquationCode(pasted: text)).typst
    #expect(typst.replacing(" ", with: "") == expected.replacing(" ", with: ""))
}

@Test func blankTextIsNoEquation() {
    #expect(EquationCode(pasted: " \n") == nil)
    #expect(EquationCode(file: "$\n\n$") == nil)
}

@Test func equationFilesHaveTheirCodeInThem() async throws {
    let source = "a < b & \"R&D\" \\ integral.cont_C f(z) dif z // so"
    let files = try await TypstRenderer().equationFiles(source, emSize: 18)
    #expect(files.code == EquationCode(typst: source))
    #expect(EquationCode(pdf: files.pdf) == files.code)
    #expect(EquationCode(svg: files.svg) == files.code)
    // One page, the size of the equation, and nothing drawn behind it.
    let document = try #require(CGPDFDocument(CGDataProvider(data: files.pdf as CFData)!))
    let layout = try await TypstRenderer().equationLayout(source, emSize: 18)
    #expect(document.numberOfPages == 1)
    let box = try #require(document.page(at: 1)).getBoxRect(.mediaBox)
    #expect(abs(box.width - layout.size.width) < 0.1 && abs(box.height - layout.size.height) < 0.1)
}

@Test func equationFilesTakeOnlyThePreambleTheyNeed() async throws {
    let preamble = "#let secret = 1\n#let vv(x) = $bold(#x)$\n#let epsilon = $E$\n"
    let renderer = TypstRenderer()
    #expect(try await renderer.equationFiles("x + 1", emSize: 18, preamble: preamble).code.preamble.isEmpty)
    // One wouldn't compile without it, the other would look different.
    for source in ["vv(x)", "epsilon"] {
        let files = try await renderer.equationFiles(source, emSize: 18, preamble: preamble)
        #expect(files.code.preamble == preamble)
        #expect(EquationCode(pdf: files.pdf) == files.code)
        #expect(EquationCode(svg: files.svg) == files.code)
    }
}

@Test func equationFilesSayNothingOfWhereTheyAreFrom() async throws {
    let package = try DocumentPackage(
        files: [PackageFile(path: "private/notes.typ", data: Data("$x$".utf8))], compileTargetPath: "private/notes.typ"
    )
    let files = try await TypstRenderer().equationFiles("x", emSize: 18, package: package, path: "private/notes.typ")
    #expect(EquationCode(pdf: files.pdf) == EquationCode(typst: "x"))
    #expect(files.pdf.range(of: Data("private".utf8)) == nil)
}

@Test func otherPicturesHaveNoCode() async throws {
    let package = try DocumentPackage(
        files: [PackageFile(path: "main.typ", data: Data("#pdf.attach(\"a.txt\", bytes(\"hi\"))\n$x$".utf8))],
        compileTargetPath: "main.typ"
    )
    #expect(EquationCode(pdf: try await TypstRenderer().previewPDF(package: package).data) == nil)
    #expect(EquationCode(pdf: Data("nothing".utf8)) == nil)
    #expect(EquationCode(svg: Data("<svg xmlns=\"http://www.w3.org/2000/svg\"/>".utf8)) == nil)
}

@Test func preambleIsWhatComesBefore() {
    let text = "#let a = 1\nText\n\n$ b $\n#let c = 2\n`raw`"
    let at = { (marker: String) in (text as NSString).range(of: marker).location }
    #expect(MathExpression.preamble(in: text, at: at("Text")) == "#let a = 1\n")
    #expect(MathExpression.preamble(in: text, at: at("b $")) == "#let a = 1\n")
    #expect(MathExpression.preamble(in: text, at: at("`raw`")) == "#let a = 1\n#let c = 2\n")
    #expect(MathExpression.preamble(in: text, at: at("aw`")) == "")
    #expect(MathExpression.preamble(in: "", at: 0) == "")
}
