// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import Foundation

#if canImport(TypesetLang)
import TypesetLang
#endif

/// An expression in one of a document's equations, picked out to be edited.
public struct MathExpression: Equatable, Sendable {
    /// Where it is in the source file.
    public var range: NSRange
    public var source: String
    /// Whether it is part of a fraction, script or root, so that anything
    /// longer put in its place needs parentheses around it.
    public var isOperand: Bool
    /// The definitions, imports and settings before it, which it may use.
    public var preamble: String

    /// The expression that `selection` covers, widened to one that means
    /// something by itself. Nil if it isn't in an equation or is empty.
    public init?(in text: String, selection: NSRange) {
        #if canImport(TypesetLang)
        guard selection.length > 0 else { return nil }
        let start = TypstSourceOffsetConverter.utf8Offset(fromUTF16Offset: selection.location, in: text)
        let end = TypstSourceOffsetConverter.utf8Offset(fromUTF16Offset: selection.upperBound, in: text)
        guard let pointer = typeset_typst_math_expression(text, UInt32(start), UInt32(end)) else { return nil }
        defer { typeset_lang_string_free(pointer) }
        guard let found = try? JSONDecoder().decode(Response?.self, from: Data(String(cString: pointer).utf8)) else {
            return nil
        }
        let utf8 = Array(text.utf8)
        guard found.start_utf8 < found.end_utf8, found.end_utf8 <= utf8.count else { return nil }
        source = String(decoding: utf8[found.start_utf8..<found.end_utf8], as: UTF8.self)
        range = NSRange(
            location: String(decoding: utf8[..<found.start_utf8], as: UTF8.self).utf16.count,
            length: source.utf16.count
        )
        isOperand = found.is_operand
        preamble = found.preamble
        #else
        return nil
        #endif
    }

    /// The same expression after the text around it was changed. Nil if the
    /// change reached into it.
    public func following(_ old: String, to new: String) -> MathExpression? {
        let before = Array(old.utf16), after = Array(new.utf16)
        guard range.upperBound <= before.count else { return nil }
        let shorter = min(before.count, after.count)
        var prefix = 0
        while prefix < shorter, before[prefix] == after[prefix] { prefix += 1 }
        if range.upperBound <= prefix { return self }
        var suffix = 0
        while suffix < shorter, before[before.count - 1 - suffix] == after[after.count - 1 - suffix] { suffix += 1 }
        guard range.location >= before.count - suffix else { return nil }
        var moved = self
        moved.range.location += after.count - before.count
        return moved
    }

    /// The definitions, imports and settings that an equation put at
    /// `location` could use; empty where there can't be one.
    public static func preamble(in text: String, at location: Int) -> String {
        // Whatever is there: the letter is an expression to ask about.
        let equation: String, offset: Int
        switch TypstInsertionContext(in: text, at: location) {
        case .math: (equation, offset) = (" x ", 1)
        case .content: (equation, offset) = ("$x$", 1)
        case .literal: return ""
        }
        let filled = (text as NSString).replacingCharacters(in: NSRange(location: location, length: 0), with: equation)
        return MathExpression(in: filled, selection: NSRange(location: location + offset, length: 1))?.preamble ?? ""
    }

    private struct Response: Decodable {
        var start_utf8: Int
        var end_utf8: Int
        var is_operand: Bool
        var preamble: String
    }

    /// `typst` as it has to be written to take this expression's place.
    public func replacement(_ typst: String) -> String {
        guard isOperand, !Self.isOneTerm(typst) else { return typst }
        return "(\(typst))"
    }

    /// Whether `typst` is a name, number, call or parenthesized group and
    /// nothing more.
    static func isOneTerm(_ typst: String) -> Bool {
        if typst.wholeMatch(of: /[\p{L}\p{M}][\p{L}\p{M}\p{N}.]*|[\p{N}.]+|"[^"]*"|\S/) != nil { return true }
        guard typst.last == ")", let open = typst.firstIndex(of: "("),
              typst[..<open].wholeMatch(of: /[\p{L}][\p{L}\p{N}.]*|/) != nil else { return false }
        var depth = 0
        for index in typst.indices[open...] {
            if typst[index] == "(" { depth += 1 }
            if typst[index] == ")" { depth -= 1 }
            if depth == 0 { return typst.index(after: index) == typst.endIndex }
        }
        return false
    }
}
