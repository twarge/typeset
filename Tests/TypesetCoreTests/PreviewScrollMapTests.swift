// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Testing
@testable import TypesetCore

/// One rectangle per character of a line of text, the way the compiler
/// reports glyphs: side by side, each as tall as the font.
private func textLine(
    _ start: Int, count: Int = 40, page: Int = 0, y: Double, x: Double = 72,
    size: Double = 11, path: String = "main.typ"
) -> [PreviewSourceRect] {
    (0..<count).map { index in
        PreviewSourceRect(
            page: page, x: x + Double(index) * 5, y: y, width: 5, height: size,
            range: SourceRange(path: path, start: start + index, end: start + index + 1)
        )
    }
}

/// Ten lines on each of two pages, fifty characters of source apart.
private func twoPagesOfText() -> [PreviewSourceRect] {
    var rects: [PreviewSourceRect] = []
    for line in 0..<10 { rects += textLine(100 + line * 50, y: 72 + Double(line) * 14) }
    for line in 0..<10 { rects += textLine(600 + line * 50, page: 1, y: 72 + Double(line) * 14) }
    return rects
}

@Test func everyLineOfPlainTextIsALandmark() throws {
    let map = try #require(PreviewScrollMap(rects: twoPagesOfText(), path: "main.typ", pageHeights: [792, 792]))
    #expect(map.anchorCount == 20)
    #expect(map.spot(forSourceOffset: 100) == .init(page: 0, y: 72))
    #expect(map.spot(forSourceOffset: 600) == .init(page: 1, y: 72))
}

@Test func betweenTwoLinesThePageMovesInStepWithTheSource() throws {
    let map = try #require(PreviewScrollMap(rects: twoPagesOfText(), path: "main.typ", pageHeights: [792, 792]))
    #expect(abs(map.spot(forSourceOffset: 125).y - 79) < 0.001)
    #expect(abs(map.sourceOffset(for: .init(page: 1, y: 79)) - 625) < 0.001)
    // The last line of page 1 to the first of page 2: down the rest of the
    // page, then down the top of the next.
    #expect(map.spot(forSourceOffset: 575) == .init(page: 0, y: 531))
}

@Test func aFileThatIsPartOfTheDocumentStaysWithWhatItDrew() throws {
    let map = try #require(PreviewScrollMap(rects: twoPagesOfText(), path: "main.typ", pageHeights: [792, 792]))
    #expect(map.spot(forSourceOffset: 0) == .init(page: 0, y: 72))
    #expect(map.spot(forSourceOffset: 99_999) == .init(page: 1, y: 198))
    #expect(map.sourceOffset(for: .init(page: 0, y: 0)) == 100)
}

@Test func pagesDrawnFromAnotherFileAreNotCovered() throws {
    var rects = textLine(0, y: 72, path: "main.typ")
    for line in 0..<10 { rects += textLine(100 + line * 50, page: 1, y: 72 + Double(line) * 14, path: "chapter.typ") }
    rects += textLine(900, page: 2, y: 72, path: "main.typ")
    let map = try #require(PreviewScrollMap(rects: rects, path: "chapter.typ", pageHeights: [792, 792, 792]))
    #expect(!map.covers(.init(page: 0, y: 400)))
    #expect(map.covers(.init(page: 1, y: 100)))
    #expect(!map.covers(.init(page: 2, y: 72)))
}

@Test func theCompiledFileRunsFromTheTopOfTheFirstPageToTheFootOfTheLast() throws {
    let map = try #require(PreviewScrollMap(
        rects: twoPagesOfText(), path: "main.typ", pageHeights: [792, 792],
        sourceLength: 1200, spansDocument: true
    ))
    #expect(map.spot(forSourceOffset: 0) == .init(page: 0, y: 0))
    #expect(map.spot(forSourceOffset: 1200) == .init(page: 1, y: 792))
    // A preamble that draws nothing is spread over the top margin.
    #expect(abs(map.sourceOffset(for: .init(page: 0, y: 36)) - 50) < 0.001)
}

@Test func aHeadingGoesToItsSectionNotToTheOutline() throws {
    var rects = textLine(50, count: 10, y: 72)
    for (index, heading) in [1000, 2000, 3000].enumerated() {
        rects += textLine(heading, count: 12, y: 120 + Double(index) * 14)
    }
    rects += textLine(100, y: 200) + textLine(150, y: 214)
    for (index, heading) in [1000, 2000, 3000].enumerated() {
        rects += textLine(heading, count: 12, page: index + 1, y: 72, size: 16)
        for line in 0..<6 {
            rects += textLine(heading + 20 + line * 50, page: index + 1, y: 100 + Double(line) * 14)
        }
    }
    let map = try #require(PreviewScrollMap(rects: rects, path: "main.typ", pageHeights: [792, 792, 792, 792]))
    #expect(map.spot(forSourceOffset: 1000) == .init(page: 1, y: 72))
    #expect(map.spot(forSourceOffset: 2000) == .init(page: 2, y: 72))
    #expect(map.spot(forSourceOffset: 100) == .init(page: 0, y: 200))
}

@Test func headersAndFootnotesDoNotPullThePageAbout() throws {
    var rects: [PreviewSourceRect] = []
    for page in 0..<3 {
        // A running header written once, in the preamble.
        rects += textLine(20, count: 8, page: page, y: 30, size: 9)
        for line in 0..<12 {
            rects += textLine(200 + page * 1000 + line * 50, page: page, y: 72 + Double(line) * 14)
        }
        // A footnote written inside the third line, drawn at the foot.
        rects += textLine(200 + page * 1000 + 145, count: 5, page: page, y: 740, size: 8)
    }
    let map = try #require(PreviewScrollMap(rects: rects, path: "main.typ", pageHeights: [792, 792, 792]))
    #expect(map.spot(forSourceOffset: 1200) == .init(page: 1, y: 72))
    let footnote = map.spot(forSourceOffset: 347)
    #expect(footnote.page == 0 && footnote.y < 130)

    var last = -Double.infinity
    for offset in stride(from: 0.0, through: 3500, by: 7) {
        let spot = map.spot(forSourceOffset: offset)
        let position = Double(spot.page) * 792 + spot.y
        #expect(position >= last, "went back up at \(offset)")
        last = position
    }
}

@Test func aHeadingNumberedFromThePreambleIsStillALandmark() throws {
    var rects = textLine(300, y: 72)
    // "1.2" comes from the numbering pattern, far above; the title follows.
    rects += textLine(40, count: 3, y: 100, size: 14) + textLine(352, count: 10, y: 100, x: 90, size: 14)
    rects += textLine(370, y: 124)
    let map = try #require(PreviewScrollMap(rects: rects, path: "main.typ", pageHeights: [792]))
    #expect(map.spot(forSourceOffset: 352) == .init(page: 0, y: 100))
}

@Test func aPageInColumnsIsTakenAsOnePiece() throws {
    var rects: [PreviewSourceRect] = []
    for line in 0..<30 { rects += textLine(100 + line * 50, count: 30, y: 72 + Double(line) * 14) }
    for line in 0..<30 { rects += textLine(1600 + line * 50, count: 30, y: 72 + Double(line) * 14, x: 320) }
    for line in 0..<5 { rects += textLine(3100 + line * 50, count: 30, page: 1, y: 72 + Double(line) * 14) }
    let map = try #require(PreviewScrollMap(rects: rects, path: "main.typ", pageHeights: [792, 792]))
    #expect(map.spot(forSourceOffset: 100) == .init(page: 0, y: 72))
    // The second column begins halfway through the page's source, so the
    // page is halfway down: neither back at the top nor stuck at the foot.
    let secondColumn = map.spot(forSourceOffset: 1600)
    #expect(secondColumn.page == 0 && (250...300).contains(secondColumn.y))
    #expect(map.spot(forSourceOffset: 3100) == .init(page: 1, y: 72))
}

@Test func onlyTheFileInTheEditorCounts() {
    let rects = textLine(0, y: 72, path: "chapter.typ")
    #expect(PreviewScrollMap(rects: rects, path: "main.typ", pageHeights: [792]) == nil)
    #expect(PreviewScrollMap(rects: rects, path: "chapter.typ", pageHeights: [792]) != nil)
}

/// The real compiler, over the things that are drawn out of the order they
/// were written in.
@Test func aCompiledDocumentScrollsOneWay() async throws {
    var source = """
    #set page(width: 300pt, height: 400pt, margin: 40pt, header: [Running header])
    #set heading(numbering: "1.1")
    #outline()

    """
    for section in 1...4 {
        source += "\n= Section \(section)\n\n"
        for paragraph in 1...4 {
            source += "Paragraph \(paragraph) of section \(section)#footnote[Note \(paragraph).] " + String(repeating: "word ", count: 60) + "\n\n"
        }
    }
    let package = try DocumentPackage(files: [PackageFile(path: "main.typ", data: Data(source.utf8))])
    let preview = try await TypstRenderer().previewPDF(package: package)
    let pageCount = (preview.sourceRects.map(\.page).max() ?? 0) + 1
    #expect(pageCount > 3)

    let length = (source as NSString).length
    let map = try #require(PreviewScrollMap(
        rects: preview.sourceRects, path: "main.typ",
        pageHeights: Array(repeating: 400, count: pageCount),
        sourceLength: length, spansDocument: true
    ))

    var last = -Double.infinity
    for offset in stride(from: 0.0, through: Double(length), by: 5) {
        let spot = map.spot(forSourceOffset: offset)
        let position = Double(spot.page) * 400 + spot.y
        #expect(position >= last, "went back up at \(offset)")
        last = position
    }

    // Each heading is found over its section, on a later page than the
    // outline that also lists it, and the text after it is close by.
    var previousPage = 0
    for section in 1...4 {
        let heading = (source as NSString).range(of: "= Section \(section)\n").location + 2
        let body = (source as NSString).range(of: "Paragraph 1 of section \(section)").location
        let headingSpot = map.spot(forSourceOffset: Double(heading))
        let bodySpot = map.spot(forSourceOffset: Double(body))
        #expect(headingSpot.page >= previousPage)
        if section > 1 { #expect(headingSpot.page > 0) }
        let gap = Double(bodySpot.page - headingSpot.page) * 400 + bodySpot.y - headingSpot.y
        #expect(gap > 0 && gap < 120, "section \(section): heading \(headingSpot), text \(bodySpot)")
        previousPage = headingSpot.page

        // And back: the page at the heading is the heading in the source.
        #expect(abs(map.sourceOffset(for: headingSpot) - Double(heading)) < 2)
    }
}

// MARK: - The line being matched

@Test func theMatchedLineIsTheMiddleOfTheView() {
    let viewport = ScrollSyncViewport(offset: 2000, length: 500, contentLength: 5000)
    #expect(viewport.referencePosition == 2250)
    #expect(viewport.offset(forReferencePosition: 2250) == 2000)
}

@Test func bothEndsOfTheContentAreReached() {
    #expect(ScrollSyncViewport(offset: 0, length: 500, contentLength: 5000).referencePosition == 0)
    #expect(ScrollSyncViewport(offset: 4500, length: 500, contentLength: 5000).referencePosition == 5000)
    let viewport = ScrollSyncViewport(offset: 0, length: 500, contentLength: 5000)
    #expect(viewport.offset(forReferencePosition: 0) == 0)
    #expect(viewport.offset(forReferencePosition: 5000) == 4500)
}

@Test func scrollingAndTheMatchedLineAreEachOthersInverse() {
    for (length, content) in [(500.0, 5000.0), (500.0, 1000.0), (500.0, 700.0), (500.0, 501.0)] {
        let range = content - length
        var last = -Double.infinity
        for step in 0...200 {
            let offset = range * Double(step) / 200
            let viewport = ScrollSyncViewport(offset: offset, length: length, contentLength: content)
            let position = viewport.referencePosition
            #expect(position >= last)
            #expect(abs(viewport.offset(forReferencePosition: position) - offset) < 0.0001)
            last = position
        }
    }
}

@Test func contentThatFitsDoesNotScroll() {
    let viewport = ScrollSyncViewport(offset: 0, length: 500, contentLength: 300)
    #expect(viewport.range == 0)
    #expect(viewport.offset(forReferencePosition: 100) == 0)
}
