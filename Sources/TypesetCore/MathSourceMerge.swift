// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Carries a change made by hand back into the source it started as.
///
/// An equation read from handwriting comes back in the reader's words: bold is
/// lost, a definition of the document's is spelled out, and a letter it always
/// misreads is misread again. So the equation is read before it is changed as
/// well as after, and only what differs between those two is changed in the
/// source.
public enum MathSourceMerge {
    /// `source` with the changes that turn `before` into `after`. Where
    /// `source` says the same in a way that can't be told, it is left with
    /// `after`'s wording, which may not fit the rest: compile the result.
    public static func merge(source: String, before: String, after: String) -> String {
        let base = tokens(in: before), ours = tokens(in: source), theirs = tokens(in: after)
        let kept = matches(base, ours), read = matches(base, theirs)
        var result = ""
        func append(_ tokens: ArraySlice<Token>) {
            for token in tokens {
                let isGlued = result.last.map(isWordCharacter) == true && token.text.first.map(isWordCharacter) == true
                if token.space.isEmpty, isGlued { result += " " }
                result += (result.isEmpty ? "" : token.space) + token.text
            }
        }
        // What lies between the tokens that all three share is settled a
        // stretch at a time.
        var (b, o, t) = (0, 0, 0)
        for index in 0...base.count {
            let (nextOurs, nextTheirs): (Int, Int)
            if index == base.count {
                (nextOurs, nextTheirs) = (ours.count, theirs.count)
            } else {
                guard let inOurs = kept[index], let inTheirs = read[index] else { continue }
                (nextOurs, nextTheirs) = (inOurs, inTheirs)
            }
            append(settle(was: base[b..<index], mine: ours[o..<nextOurs], new: theirs[t..<nextTheirs]))
            if index < base.count { append(ours[nextOurs...nextOurs]) }
            (b, o, t) = (index + 1, nextOurs + 1, nextTheirs + 1)
        }
        return result
    }

    /// One stretch of the source, `mine`, given how it was read before and
    /// after.
    private static func settle(
        was: ArraySlice<Token>, mine: ArraySlice<Token>, new: ArraySlice<Token>
    ) -> ArraySlice<Token> {
        if new == was || new == mine { return mine }
        if mine == was {
            var new = new
            if let first = mine.first, !new.isEmpty { new[new.startIndex].space = first.space }
            return new
        }
        // The change itself, without what surrounds it on both sides.
        let lead = zip(was, new).prefix { $0 == $1 }.count
        let trail = zip(was.dropFirst(lead).reversed(), new.dropFirst(lead).reversed()).prefix { $0 == $1 }.count
        let removed = was.dropFirst(lead).dropLast(trail)
        var added = new.dropFirst(lead).dropLast(trail)
        if removed.isEmpty {
            // Something was only added: at one end, or after a token to go by.
            if lead == 0 { return added + mine }
            if trail == 0 { return mine + added }
            if let place = only(was.dropFirst(lead - 1).prefix(1), in: mine) {
                return mine[..<place.upperBound] + added + mine[place.upperBound...]
            }
            return new
        }
        // The E of bold(E), which was read as just E.
        if let place = only(removed, in: mine) {
            if !added.isEmpty { added[added.startIndex].space = mine[place.lowerBound].space }
            return mine[..<place.lowerBound] + added + mine[place.upperBound...]
        }
        // Misread before and not after: it says what the source does.
        return only(new, in: mine) == nil ? new : mine
    }

    /// Where `part` is in `tokens`, if it is there exactly once.
    private static func only(_ part: ArraySlice<Token>, in tokens: ArraySlice<Token>) -> Range<Int>? {
        guard !part.isEmpty, tokens.count >= part.count else { return nil }
        let found = (tokens.startIndex...(tokens.endIndex - part.count)).filter { tokens[$0..<($0 + part.count)] == part }
        return found.count == 1 ? found[0]..<(found[0] + part.count) : nil
    }

    /// Tokens are equal if they mean the same: `<=` is `lt.eq`.
    struct Token: Equatable {
        var space: String
        var text: String
        private var meaning: String

        init(space: String, text: String) {
            self.space = space
            self.text = text
            meaning = MathSourceMerge.shorthands[text] ?? TypstSymbol.textByName[text] ?? text
        }

        static func == (a: Token, b: Token) -> Bool { a.meaning == b.meaning }
    }

    /// Typst's shorthands in math, longest first where one starts another.
    private static let shorthandList: [(String, String)] = [
        ("<==>", "⟺"), ("<-->", "⟷"), ("...", "…"), ("-->", "⟶"), ("<--", "⟵"), ("==>", "⟹"), ("<==", "⟸"), ("<=>", "⇔"),
        ("<->", "↔"), ("|->", "↦"), ("->>", "↠"), (">->", "↣"), ("<<<", "⋘"), (">>>", "⋙"), ("::=", "⩴"), ("~~>", "⟿"),
        ("->", "→"), ("<-", "←"), ("=>", "⇒"), ("<=", "≤"), (">=", "≥"), ("!=", "≠"), ("<<", "≪"), (">>", "≫"),
        (":=", "≔"), ("=:", "≕"), ("~>", "⇝"), ("[|", "⟦"), ("|]", "⟧"), ("||", "‖"),
    ]
    fileprivate static let shorthands = Dictionary(uniqueKeysWithValues: shorthandList).merging(["oo": "∞"]) { $1 }

    private static func isWordCharacter(_ character: Character) -> Bool { character.isLetter || character.isNumber }

    static func tokens(in source: String) -> [Token] {
        var result: [Token] = []
        var rest = Substring(source)
        while !rest.isEmpty {
            let space = rest.prefix { $0.isWhitespace }
            rest = rest[space.endIndex...]
            guard !rest.isEmpty else { break }
            let text = shorthandList.first { rest.hasPrefix($0.0) }.map { rest.prefix($0.0.count) }
                ?? rest.prefixMatch(of: /"(?:[^"\\]|\\.)*"|#?[\p{L}][\p{L}\p{M}\p{N}]*(?:\.[\p{L}]+)*|\p{N}+(?:\.\p{N}+)?|\\./)?.output
                ?? rest.prefix(1)
            result.append(Token(space: String(space), text: String(text)))
            rest = rest[text.endIndex...]
        }
        return result
    }

    /// For each token of `a`, where it is in `b`, along the longest common
    /// subsequence.
    private static func matches(_ a: [Token], _ b: [Token]) -> [Int: Int] {
        var lengths = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in a.indices.reversed() {
            for j in b.indices.reversed() {
                lengths[i][j] = a[i] == b[j]
                    ? lengths[i + 1][j + 1] + 1 : max(lengths[i + 1][j], lengths[i][j + 1])
            }
        }
        var result: [Int: Int] = [:]
        var (i, j) = (0, 0)
        while i < a.count, j < b.count {
            if a[i] == b[j] {
                result[i] = j
                (i, j) = (i + 1, j + 1)
            } else if lengths[i + 1][j] >= lengths[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return result
    }
}
