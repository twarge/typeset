// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation

/// An equation's Typst source, as it travels inside a picture of it.
///
/// A PDF has it as an attached file, `equation.typ`, and an SVG in its
/// metadata, so that an equation dragged into another app can come back later
/// and be edited. It is a complete Typst file: it compiles to the equation.
public struct EquationCode: Equatable, Sendable {
    /// Math markup, without its dollar signs.
    public var typst: String
    /// The definitions, imports and settings it needs, if any.
    public var preamble: String

    public init(typst: String, preamble: String = "") {
        self.typst = typst
        self.preamble = preamble
    }

    // MARK: As a file

    static let fileName = "equation.typ"
    private static let opening = "$\n", closing = "\n$"

    /// The Typst file. The dollar signs have lines of their own, which is how
    /// the equation is told from what comes before it.
    public var file: String {
        (preamble.isEmpty || preamble.hasSuffix("\n") ? preamble : preamble + "\n") + Self.opening + typst + Self.closing + "\n"
    }

    public init?(file: String) {
        let text = file.replacing("\r\n", with: "\n").trimmingCharacters(in: .newlines)
        guard text.hasSuffix(Self.closing) else { return nil }
        let rest = text.dropLast(Self.closing.count)
        if let range = rest.range(of: "\n" + Self.opening, options: .backwards) {
            self.init(typst: String(rest[range.upperBound...]), preamble: rest[..<range.lowerBound] + "\n")
        } else if rest.hasPrefix(Self.opening) {
            self.init(typst: String(rest.dropFirst(Self.opening.count)))
        } else {
            return nil
        }
        if typst.allSatisfy(\.isWhitespace) { return nil }
    }

    // MARK: From text

    /// An equation someone copied as text: Typst or LaTeX, with or without
    /// its dollar signs.
    public init?(pasted text: String) {
        if let code = EquationCode(file: text) {
            self = code
            return
        }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Typst has commands only after a hash; its backslash breaks a line
        // or escapes one character.
        if text.contains(/\\[A-Za-z]{2}|\\[\[(]/), let typst = try? LaTeXMathConverter.typst(from: text) {
            self.init(typst: typst)
            return
        }
        var typst = Substring(text)
        for dollars in ["$$", "$"] where typst.count > 2 * dollars.count && typst.hasPrefix(dollars) && typst.hasSuffix(dollars) {
            typst = typst.dropFirst(dollars.count).dropLast(dollars.count)
            break
        }
        self.init(typst: typst.trimmingCharacters(in: .whitespacesAndNewlines))
        if self.typst.isEmpty { return nil }
    }

    // MARK: In a PDF

    /// The code attached to a PDF of an equation; nil for any other PDF.
    public init?(pdf data: Data) {
        guard let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider),
              let catalog = document.catalog else { return nil }
        var names: CGPDFDictionaryRef?, files: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(catalog, "Names", &names), let names,
              CGPDFDictionaryGetDictionary(names, "EmbeddedFiles", &files), let files,
              let text = Self.attachment(in: files, depth: 0) else { return nil }
        self.init(file: text)
    }

    /// Looks through a name tree of attached files. `depth` is for a broken
    /// file, whose tree could go around in a circle.
    private static func attachment(in node: CGPDFDictionaryRef, depth: Int) -> String? {
        guard depth < 8 else { return nil }
        var entries: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(node, "Names", &entries), let entries {
            // A name, then what it names.
            for index in stride(from: 1, to: CGPDFArrayGetCount(entries), by: 2) {
                var specification: CGPDFDictionaryRef?
                guard CGPDFArrayGetDictionary(entries, index, &specification), let specification,
                      ["UF", "F"].contains(where: { string($0, in: specification) == fileName }) else { continue }
                var file: CGPDFDictionaryRef?, stream: CGPDFStreamRef?
                guard CGPDFDictionaryGetDictionary(specification, "EF", &file), let file,
                      CGPDFDictionaryGetStream(file, "F", &stream) || CGPDFDictionaryGetStream(file, "UF", &stream),
                      let stream else { continue }
                var format = CGPDFDataFormat.raw
                if let data = CGPDFStreamCopyData(stream, &format) { return String(data: data as Data, encoding: .utf8) }
            }
        }
        var kids: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(node, "Kids", &kids), let kids else { return nil }
        for index in 0..<CGPDFArrayGetCount(kids) {
            var kid: CGPDFDictionaryRef?
            if CGPDFArrayGetDictionary(kids, index, &kid), let kid, let found = attachment(in: kid, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    private static func string(_ key: String, in dictionary: CGPDFDictionaryRef) -> String? {
        var value: CGPDFStringRef?
        guard CGPDFDictionaryGetString(dictionary, key, &value), let value else { return nil }
        return CGPDFStringCopyTextString(value) as String?
    }

    // MARK: In an SVG

    private static let namespace = "https://twarge.com/typeset"

    /// `svg` with the code in its metadata.
    func embedded(inSVG svg: String) -> String {
        guard let start = svg.range(of: "<svg"), let end = svg[start.upperBound...].firstIndex(of: ">") else { return svg }
        let escaped = file.replacing("&", with: "&amp;").replacing("<", with: "&lt;").replacing(">", with: "&gt;")
        var result = svg
        result.insert(
            contentsOf: "<metadata><typeset:equation xmlns:typeset=\"\(Self.namespace)\">\(escaped)</typeset:equation></metadata>",
            at: svg.index(after: end)
        )
        return result
    }

    /// The code in an SVG of an equation; nil for any other SVG.
    public init?(svg data: Data) {
        // Most don't have it, and some are large.
        guard data.range(of: Data(Self.namespace.utf8)) != nil else { return nil }
        let reader = MetadataReader(namespace: Self.namespace)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = reader
        parser.parse()
        guard reader.isComplete else { return nil }
        self.init(file: reader.text)
    }

    private final class MetadataReader: NSObject, XMLParserDelegate {
        let namespace: String
        var text = ""
        var isComplete = false
        private var isInside = false

        init(namespace: String) { self.namespace = namespace }

        func parser(
            _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
            attributes: [String: String]
        ) {
            isInside = name == "equation" && namespaceURI == namespace
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if isInside { text += string }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard isInside else { return }
            isComplete = true
            parser.abortParsing()
        }
    }
}

/// An equation as pictures for other apps, each with its code inside.
public struct EquationFiles: Equatable, Sendable {
    public var code: EquationCode
    public var pdf: Data
    public var svg: Data
}
