// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import Foundation

#if canImport(TypesetLang)
import TypesetLang
#endif

/// What Typst would read an insertion at some place in a source file as.
public enum TypstInsertionContext: String, Sendable {
    /// Inside an equation, where symbols go by name.
    case math
    /// Markup, or code: either takes an equation.
    case content
    /// A string, raw text, a comment or a file that isn't Typst, where a name
    /// would stay a name.
    case literal

    /// Asks Typst's own parser about the caret at `utf16Offset`.
    public init(in text: String, at utf16Offset: Int) {
        self = .content
        #if canImport(TypesetLang)
        let offset = TypstSourceOffsetConverter.utf8Offset(fromUTF16Offset: utf16Offset, in: text)
        // A C string ends at the first NUL, so a text holding one is only
        // parsed that far.
        if let pointer = typeset_typst_insertion_context(text, UInt32(offset)) {
            defer { typeset_lang_string_free(pointer) }
            self = TypstInsertionContext(rawValue: String(cString: pointer)) ?? .content
        }
        #endif
    }
}

/// A drawn symbol or equation, as text to put in a source file.
public enum TypstInsertion {
    /// What replaces `range` of `text` to insert `symbol` there.
    public static func text(for symbol: TypstSymbol, in text: String, replacing range: NSRange, context: TypstInsertionContext) -> String {
        switch context {
        case .math: spaced(symbol.name, in: text, replacing: range)
        case .content: "$\(symbol.name)$"
        // Without the selector that only says which shape of it to draw.
        case .literal: String(String.UnicodeScalarView(symbol.text.unicodeScalars.filter { !(0xFE00...0xFE0F).contains($0.value) }))
        }
    }

    /// What replaces `range` of `text` to insert an equation there. On a line
    /// of its own it is set as a block, as Typst does when spaces pad it.
    public static func text(forEquation equation: String, in text: String, replacing range: NSRange, context: TypstInsertionContext) -> String {
        if context == .math { return spaced(equation, in: text, replacing: range) }
        let source = text as NSString
        let line = source.lineRange(for: range)
        let before = source.substring(with: NSRange(location: line.location, length: range.location - line.location))
        let after = source.substring(with: NSRange(location: range.upperBound, length: line.upperBound - range.upperBound))
        let isAlone = (before + after).allSatisfy(\.isWhitespace)
        return isAlone || equation.contains("\n") ? "$ \(equation) $" : "$\(equation)$"
    }

    /// Keeps a name from running into its neighbors: `x` then `alpha` would
    /// be the unknown `xalpha`, and `arrow.r` then `(` a call.
    private static func spaced(_ insertion: String, in text: String, replacing range: NSRange) -> String {
        let source = text as NSString
        let before = source.substring(to: range.location).last
        let after = source.substring(from: range.upperBound).first
        let needsLeading = before.map { $0.isLetter || $0.isNumber || $0 == "." } ?? false
        let needsTrailing = after.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "(" } ?? false
        return (needsLeading ? " " : "") + insertion + (needsTrailing ? " " : "")
    }
}
