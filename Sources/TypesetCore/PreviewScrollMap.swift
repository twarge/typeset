// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Lines one source file up with the pages it drew, so the editor and the
/// preview can be scrolled together.
///
/// It is built from the same page rectangles as clicking the preview, but
/// answers a different question. A click wants the one thing under it; a
/// scroll wants a place in the source for every height of the document and
/// the reverse, and wants both to keep moving the same way: scrolling down
/// in one pane must never send the other one back up. So the map keeps only
/// a set of landmarks that run in the same order in the source and on the
/// pages, and reads everything between two of them off a straight line.
///
/// What gets left out is whatever was drawn out of the order it was written
/// in: a heading repeated in the outline, a running header, a footnote at
/// the foot of its page, a figure floated to the top. Where a whole page
/// runs out of order (columns, each starting again from the top) the page is
/// taken as one piece instead, its source spread evenly down its height.
public struct PreviewScrollMap: Equatable, Sendable {
    /// A height on a page, in points down from the page's top edge.
    public struct Spot: Equatable, Sendable {
        public var page: Int
        public var y: Double

        public init(page: Int, y: Double) {
            self.page = page
            self.y = y
        }
    }

    /// A UTF-16 offset into the source, and how far down the document it was
    /// drawn: in points, with the pages stacked one under the other and
    /// nothing between them.
    struct Anchor: Equatable, Sendable {
        var offset: Double
        var position: Double
    }

    private(set) var anchors: [Anchor]
    /// Where each page starts, and after the last one where the document ends.
    private let pageTops: [Double]

    /// The number of landmarks the map runs through.
    public var anchorCount: Int { anchors.count }

    /// - Parameters:
    ///   - rects: Everything the compiler drew, in the order it drew it.
    ///   - path: The file the editor is showing.
    ///   - pageHeights: The height of each page, in points.
    ///   - sourceLength: The file's length in UTF-16 units, where known.
    ///   - spansDocument: Whether the file is the one compiled, so that its
    ///     start and end are the document's. Its first line then goes with
    ///     the top of the first page and its last with the foot of the last
    ///     one, whatever was drawn from them. Any other file is one part of
    ///     the document, and its ends stay with the first and last thing it
    ///     drew.
    ///
    /// Nil when nothing on the pages came from the file.
    public init?(
        rects: [PreviewSourceRect],
        path: String,
        pageHeights: [Double],
        sourceLength: Int? = nil,
        spansDocument: Bool = false
    ) {
        guard !pageHeights.isEmpty else { return nil }
        var tops: [Double] = [0]
        tops.reserveCapacity(pageHeights.count + 1)
        for height in pageHeights {
            tops.append(tops[tops.count - 1] + (height.isFinite ? max(0, height) : 0))
        }
        pageTops = tops

        let lines = Self.lines(in: rects, path: path, pageCount: pageHeights.count)
        var candidates: [Anchor] = []
        candidates.reserveCapacity(lines.count)
        var start = 0
        while start < lines.count {
            var end = start
            while end < lines.count, lines[end].page == lines[start].page { end += 1 }
            let top = tops[lines[start].page]
            for line in Self.landmarks(onPage: lines[start..<end]) {
                candidates.append(Anchor(offset: Double(line.offset), position: top + line.top))
            }
            start = end
        }

        // The same place in the source may have been drawn more than once.
        // Sorted with the lowest on the page first among those, so that no
        // two of them can follow one another.
        candidates.sort { ($0.offset, -$0.position) < ($1.offset, -$1.position) }
        let chosen = Self.longestRun(candidates.map(\.position), strictly: false, nearest: candidates.map(\.offset))

        var kept: [Anchor] = []
        kept.reserveCapacity(chosen.count)
        for index in chosen {
            let anchor = candidates[index]
            if let last = kept.last {
                // Another piece of a line already marked would only make
                // the preview pause partway along it.
                guard anchor.offset > last.offset, anchor.position - last.position >= Self.lineTolerance else { continue }
            }
            kept.append(anchor)
        }
        guard let first = kept.first, let last = kept.last else { return nil }

        if spansDocument {
            if first.offset > 0, first.position > 0 {
                kept.insert(Anchor(offset: 0, position: 0), at: 0)
            }
            if let sourceLength {
                let end = Anchor(offset: Double(sourceLength), position: tops[tops.count - 1])
                if end.offset > last.offset, end.position > last.position {
                    kept.append(end)
                }
            }
        }
        anchors = kept
    }

    /// Where the pages show what is at `offset` in the source. Source before
    /// the first landmark or after the last stays with that landmark.
    public func spot(forSourceOffset offset: Double) -> Spot {
        spot(atPosition: Self.interpolate(offset, in: anchors, from: \.offset, to: \.position))
    }

    /// The place in the source that drew `spot`, as a UTF-16 offset: whole
    /// where a landmark is, and in between two of them a fraction of the way
    /// from one to the other.
    public func sourceOffset(for spot: Spot) -> Double {
        let page = min(max(0, spot.page), pageTops.count - 2)
        let height = pageTops[page + 1] - pageTops[page]
        let position = pageTops[page] + min(max(0, spot.y.isFinite ? spot.y : 0), height)
        return Self.interpolate(position, in: anchors, from: \.position, to: \.offset)
    }

    /// Whether `spot` is within what the file drew, from its first landmark
    /// to its last. Outside that the pages are showing some other file, and
    /// there is nowhere in this one to scroll to.
    public func covers(_ spot: Spot) -> Bool {
        guard let first = anchors.first, let last = anchors.last else { return false }
        let page = min(max(0, spot.page), pageTops.count - 2)
        let position = pageTops[page] + (spot.y.isFinite ? spot.y : 0)
        return position >= first.position - Self.lineTolerance && position <= last.position + Self.lineTolerance
    }

    private func spot(atPosition position: Double) -> Spot {
        var low = 0
        var high = pageTops.count - 2
        while low < high {
            let middle = (low + high + 1) / 2
            if pageTops[middle] <= position { low = middle } else { high = middle - 1 }
        }
        let height = pageTops[low + 1] - pageTops[low]
        return Spot(page: low, y: min(max(0, position - pageTops[low]), height))
    }

    /// Reads `value` off the straight lines between the anchors, which run
    /// upward in both `from` and `to`. Past either end it stays at the end.
    private static func interpolate(
        _ value: Double,
        in anchors: [Anchor],
        from: KeyPath<Anchor, Double>,
        to: KeyPath<Anchor, Double>
    ) -> Double {
        guard let first = anchors.first, let last = anchors.last else { return 0 }
        guard value.isFinite, value > first[keyPath: from] else { return first[keyPath: to] }
        guard value < last[keyPath: from] else { return last[keyPath: to] }
        // The last anchor at or before the value.
        var low = 0
        var high = anchors.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if anchors[middle][keyPath: from] <= value { low = middle } else { high = middle - 1 }
        }
        let lower = anchors[low]
        let upper = anchors[min(low + 1, anchors.count - 1)]
        let span = upper[keyPath: from] - lower[keyPath: from]
        guard span > 0 else { return lower[keyPath: to] }
        let fraction = (value - lower[keyPath: from]) / span
        return lower[keyPath: to] + fraction * (upper[keyPath: to] - lower[keyPath: to])
    }

    // MARK: - Lines

    /// A stretch of the source drawn along one line of a page.
    private struct Line {
        var page: Int
        /// Where in the source the line begins.
        var offset: Int
        var top: Double
        var bottom: Double
        var lastStart: Int
        var lastEnd: Int
    }

    /// Two landmarks closer together than this are on the same line.
    private static let lineTolerance = 1.0
    /// A jump ahead in the source of more than this, within a line, starts a
    /// new stretch: the title after a heading's number, which was written
    /// with the numbering far above it.
    private static let sourceJump = 96
    /// Pages with fewer lines than this are never taken as one piece.
    private static let fewestLinesForColumns = 8
    /// The share of a page's lines that must run downward for the page to
    /// be followed line by line.
    private static let orderedShare = 0.7

    /// Gathers the rectangles into lines. The compiler draws a line's glyphs
    /// one after the other, each in a box as tall as its font and standing on
    /// the baseline, so a rectangle belongs to the line before it when its
    /// middle falls inside that line and the source runs on from it.
    private static func lines(in rects: [PreviewSourceRect], path: String, pageCount: Int) -> [Line] {
        var lines: [Line] = []
        for rect in rects where rect.range.path == path {
            guard rect.page >= 0, rect.page < pageCount,
                  (rect.x + rect.y + rect.width + rect.height).isFinite,
                  rect.width > 0, rect.height > 0 else { continue }
            let start = rect.range.start
            let end = max(start, rect.range.end)
            let middle = rect.y + rect.height / 2
            if let line = lines.last, line.page == rect.page,
               middle >= line.top, middle <= line.bottom,
               // A box much taller or shorter is something else that
               // happens to sit there: a picture, a rule, a frame.
               min(rect.height, line.bottom - line.top) * 2.5 >= max(rect.height, line.bottom - line.top),
               start >= line.lastStart, start <= line.lastEnd + sourceJump {
                lines[lines.count - 1].lastStart = start
                lines[lines.count - 1].lastEnd = max(line.lastEnd, end)
            } else {
                lines.append(Line(
                    page: rect.page, offset: start,
                    top: rect.y, bottom: rect.y + rect.height,
                    lastStart: start, lastEnd: end
                ))
            }
        }
        return lines
    }

    /// The lines of one page that may serve as landmarks: all of them where
    /// the page reads from top to bottom, and otherwise just the first and
    /// the last of its source, at the top and the foot of what it drew.
    private static func landmarks(onPage lines: ArraySlice<Line>) -> [Line] {
        let lines = Array(lines)
        // What was written in the order it was drawn: the page's own text,
        // without the header, the footnotes and the like.
        let written = longestRun(lines.map { Double($0.offset) }, strictly: true).map { lines[$0] }
        guard written.count >= fewestLinesForColumns else { return lines }
        let downward = longestRun(written.map(\.top), strictly: false)
        guard Double(downward.count) < orderedShare * Double(written.count),
              let first = written.first, let last = written.last,
              let top = written.map(\.top).min(), let bottom = written.map(\.top).max()
        else { return lines }
        var start = first
        start.top = top
        var end = last
        end.top = bottom
        return [start, end]
    }

    /// The positions of a longest run of `values` that never goes down (or,
    /// `strictly`, always goes up), in order.
    ///
    /// Where several runs are as long, each value taken is the one nearest
    /// what was taken after it: the highest in `nearest` (by default, the
    /// last), and among equals there the largest value. For landmarks
    /// `nearest` is the place in the source, which chooses the line written
    /// just before over a heading's number, written far above; and of a
    /// heading in the outline and the same heading over its section, both
    /// at one place in the source, the one the following text is next to.
    static func longestRun(_ values: [Double], strictly: Bool, nearest: [Double]? = nil) -> [Int] {
        guard !values.isEmpty else { return [] }
        // The length of the longest run ending at each value.
        var lengths = [Int](repeating: 0, count: values.count)
        // The smallest value a run of each length can end on.
        var tails: [Double] = []
        for (index, value) in values.enumerated() {
            var low = 0
            var high = tails.count
            while low < high {
                let middle = (low + high) / 2
                let fits = strictly ? tails[middle] < value : tails[middle] <= value
                if fits { low = middle + 1 } else { high = middle }
            }
            if low == tails.count { tails.append(value) } else { tails[low] = value }
            lengths[index] = low + 1
        }

        var byLength = [[Int]](repeating: [], count: tails.count + 1)
        for (index, length) in lengths.enumerated() {
            byLength[length].append(index)
        }
        var run = [Int](repeating: 0, count: tails.count)
        var nextIndex = values.count
        var bound = Double.infinity
        for length in stride(from: tails.count, through: 1, by: -1) {
            var best: Int?
            for index in byLength[length] where index < nextIndex {
                let value = values[index]
                guard strictly ? value < bound : value <= bound else { continue }
                if let current = best {
                    let rank = (nearest?[index] ?? Double(index), value)
                    guard rank >= (nearest?[current] ?? Double(current), values[current]) else { continue }
                }
                best = index
            }
            // Every run has a run one shorter leading up to it.
            guard let best else { return [] }
            run[length - 1] = best
            nextIndex = best
            bound = values[best]
        }
        return run
    }
}

/// How far a view is scrolled, reduced to the one line of its content that is
/// matched against the other pane.
///
/// That line is the middle of what the view shows. Near either end it moves
/// toward that end instead, reaching the very top of the content when the
/// view is scrolled to the top and the very bottom at the bottom, so that
/// both panes arrive at their ends together however differently they are
/// proportioned.
public struct ScrollSyncViewport: Equatable, Sendable {
    /// How far the content is scrolled, from 0 at its top.
    public var offset: Double
    /// The height of what the view shows.
    public var length: Double
    /// The height of all the content.
    public var contentLength: Double

    public init(offset: Double, length: Double, contentLength: Double) {
        self.offset = offset
        self.length = length
        self.contentLength = contentLength
    }

    /// How far the view can be scrolled.
    public var range: Double { max(0, contentLength - length) }

    /// The distance from the top of the content to the line being matched.
    public var referencePosition: Double {
        let range = range
        guard range > 0, length > 0 else { return contentLength / 2 }
        let offset = min(max(0, offset), range)
        // Too little room for a middle stretch: the line goes down the view
        // at the pace the view goes down the content.
        guard range >= length else { return offset * contentLength / range }
        let lead = length / 2
        if offset < lead { return offset * 2 }
        if offset > range - lead { return contentLength - (range - offset) * 2 }
        return offset + lead
    }

    /// How far to scroll for the line being matched to be `position` from
    /// the top of the content.
    public func offset(forReferencePosition position: Double) -> Double {
        let range = range
        guard range > 0, length > 0, position.isFinite else { return 0 }
        let offset: Double
        if range < length {
            offset = position * range / contentLength
        } else if position < length {
            offset = position / 2
        } else if position > contentLength - length {
            offset = range - (contentLength - position) / 2
        } else {
            offset = position - length / 2
        }
        return min(max(0, offset), range)
    }
}
