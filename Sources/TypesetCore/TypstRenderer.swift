// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation
import Synchronization

#if canImport(TypesetLang)
import TypesetLang
#endif

public enum TypstRenderError: Error, LocalizedError, Sendable {
    case noMainFile
    case packageStorageUnavailable
    case commandFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noMainFile:
            "No Typst source file was found in this package."
        case .packageStorageUnavailable:
            "Typeset could not create a package cache for automatic Typst imports."
        case .commandFailed(let message):
            message
        }
    }
}

public protocol TypstRendering: Sendable {
    func preview(package: DocumentPackage) async throws -> HTMLPreview
    func previewPDF(package: DocumentPackage) async throws -> PDFPreview
    func exportPDF(package: DocumentPackage, to outputURL: URL) async throws
}

public struct PDFPreview: Equatable, Sendable {
    public var data: Data
    public var sourceRects: [PreviewSourceRect]
    /// Compiler diagnostics from this render, formatted as
    /// `file:line:column: severity: message` lines (empty when there were none).
    /// Carried so warnings surface even when the compile succeeds.
    public var diagnosticsMessage: String

    public init(data: Data, sourceRects: [PreviewSourceRect] = [], diagnosticsMessage: String = "") {
        self.data = data
        self.sourceRects = sourceRects
        self.diagnosticsMessage = diagnosticsMessage
    }
}

public struct TypstRenderer: TypstRendering {
    private let previewBuilder: PreviewHTMLBuilder
    /// The on-disk mirror for preview compiles of a package that has no folder
    /// of its own (see `compileInput`). Reused across compiles so each
    /// recompile writes only the files whose bytes changed (typically just the
    /// source being edited) instead of mirroring the entire package — a
    /// large-asset package would otherwise pay its full size in I/O on every
    /// keystroke's compile.
    private let previewWorkspace = IncrementalPackageWorkspace()

    public init(previewBuilder: PreviewHTMLBuilder = PreviewHTMLBuilder()) {
        self.previewBuilder = previewBuilder
    }

    public func preview(package: DocumentPackage) async throws -> HTMLPreview {
        guard let mainPath = package.mainTypstPath else { throw TypstRenderError.noMainFile }

        #if canImport(TypesetLang)
        let input = try compileInput(for: package) { try previewWorkspace.sync(package: package) }

        let packageStorage = try TypstPackageStorage.appSupportStorage()
        try packageStorage.createDirectories()

        let response: EmbeddedTypstRenderResponse = try await callEmbeddedTypst {
            typeset_typst_compile_svg(
                input.root,
                mainPath,
                packageStorage.localPackagesURL.path,
                packageStorage.packageCacheURL.path,
                input.overlayJSON
            )
        }
        guard response.ok else {
            throw TypstRenderError.commandFailed(response.failureMessage(fallback: "Typst preview failed."))
        }
        guard !response.pages.isEmpty else {
            throw TypstRenderError.commandFailed("Typst preview did not produce any SVG pages.")
        }
        let sourceRects = response.sourceRects.compactMap { sourceRect in
            previewSourceRect(from: sourceRect, package: package)
        }
        return previewBuilder.build(
            svgPages: response.pages,
            sourcePath: mainPath,
            sourceText: package.text(for: mainPath),
            sourceRects: sourceRects
        )
        #elseif os(macOS)
        let workspace = try TemporaryPackageWriter().write(package: package)
        defer { try? FileManager.default.removeItem(at: workspace) }

        let outputTemplate = workspace.appending(path: "preview-page-{0p}.svg")
        let inputURL = workspace.appending(path: mainPath)
        let command = TypstToolLocator().typstCommand()
        let packageStorage = try TypstPackageStorage.appSupportStorage()
        try packageStorage.createDirectories()

        try runTypst(
            command: command,
            arguments: [
                "compile",
                "--root", workspace.path,
            ] + Self.fontArguments(projectRoot: workspace) + packageStorage.compileArguments + [
                inputURL.path,
                outputTemplate.path,
            ],
            fallbackErrorMessage: "Typst preview failed."
        )

        let pages = try SVGPreviewPageLoader().loadPages(from: workspace)
        return previewBuilder.build(
            svgPages: pages,
            sourcePath: mainPath,
            sourceText: package.text(for: mainPath)
        )
        #else
        previewBuilder.build(package: package)
        #endif
    }

    public func quickLookPreview(package: DocumentPackage) async throws -> HTMLPreview {
        guard let mainPath = package.mainTypstPath else { throw TypstRenderError.noMainFile }

        #if canImport(TypesetLang)
        let input = try compileInput(for: package) { try TemporaryPackageWriter().write(package: package) }
        defer { if let mirror = input.mirror { try? FileManager.default.removeItem(at: mirror) } }

        let packageStorage = try TypstPackageStorage.appSupportStorage()
        try packageStorage.createDirectories()

        let response: EmbeddedTypstRenderResponse = try await callEmbeddedTypst {
            typeset_typst_compile_html(
                input.root,
                mainPath,
                packageStorage.localPackagesURL.path,
                packageStorage.packageCacheURL.path,
                input.overlayJSON
            )
        }
        guard response.ok else {
            throw TypstRenderError.commandFailed(response.failureMessage(fallback: "Typst HTML preview failed."))
        }
        guard let html = response.html, !html.isEmpty else {
            throw TypstRenderError.commandFailed("Typst HTML preview did not produce HTML.")
        }
        return previewBuilder.buildQuickLook(compiledHTML: html)
        #elseif os(macOS)
        let workspace = try TemporaryPackageWriter().write(package: package)
        defer { try? FileManager.default.removeItem(at: workspace) }

        let outputURL = workspace.appending(path: "quicklook.html")
        let inputURL = workspace.appending(path: mainPath)
        let command = TypstToolLocator().typstCommand()
        let packageStorage = try TypstPackageStorage.appSupportStorage()
        try packageStorage.createDirectories()

        try runTypst(
            command: command,
            arguments: [
                "compile",
                "--features", "html",
                "--root", workspace.path,
            ] + Self.fontArguments(projectRoot: workspace) + packageStorage.compileArguments + [
                inputURL.path,
                outputURL.path,
            ],
            fallbackErrorMessage: "Typst HTML preview failed."
        )
        return previewBuilder.buildQuickLook(compiledHTML: try String(contentsOf: outputURL, encoding: .utf8))
        #else
        return previewBuilder.build(package: package)
        #endif
    }

    public func previewPDF(package: DocumentPackage) async throws -> PDFPreview {
        guard let mainPath = package.mainTypstPath else { throw TypstRenderError.noMainFile }

        #if canImport(TypesetLang)
        let input = try compileInput(for: package) { try previewWorkspace.sync(package: package) }

        let packageStorage = try TypstPackageStorage.appSupportStorage()
        try packageStorage.createDirectories()

        let response: EmbeddedTypstRenderResponse = try await callEmbeddedTypst {
            typeset_typst_compile_pdf(
                input.root,
                mainPath,
                packageStorage.localPackagesURL.path,
                packageStorage.packageCacheURL.path,
                input.overlayJSON
            )
        }
        guard response.ok else {
            throw TypstRenderError.commandFailed(response.failureMessage(fallback: "Typst preview failed."))
        }
        guard let encodedPDF = response.pdfBase64,
              let data = Data(base64Encoded: encodedPDF) else {
            throw TypstRenderError.commandFailed("Typst preview did not produce PDF data.")
        }
        let sourceRects = response.sourceRects.compactMap { sourceRect in
            previewSourceRect(from: sourceRect, package: package)
        }
        return PDFPreview(data: data, sourceRects: sourceRects, diagnosticsMessage: response.diagnosticsMessage)
        #elseif os(macOS)
        let workspace = try previewWorkspace.sync(package: package)

        let outputURL = workspace.appending(path: "preview.pdf")
        let inputURL = workspace.appending(path: mainPath)
        let command = TypstToolLocator().typstCommand()
        let packageStorage = try TypstPackageStorage.appSupportStorage()
        try packageStorage.createDirectories()

        try runTypst(
            command: command,
            arguments: [
                "compile",
                "--root", workspace.path,
            ] + Self.fontArguments(projectRoot: workspace) + packageStorage.compileArguments + [
                inputURL.path,
                outputURL.path,
            ],
            fallbackErrorMessage: "Typst preview failed."
        )
        return PDFPreview(data: try Data(contentsOf: outputURL))
        #else
        throw TypstRenderError.commandFailed("PDF preview requires embedded Typst.")
        #endif
    }

    /// Sets `equation`, math markup without its dollar signs, by itself.
    ///
    /// With a `package`, it is set as if in the package's file at `path`,
    /// after `preamble`, so that it can use what the document defines.
    public func equationLayout(
        _ equation: String, emSize: CGFloat, preamble: String = "", package: DocumentPackage? = nil, path: String = "main.typ"
    ) async throws -> EquationLayout {
        #if canImport(TypesetLang)
        let input = try equationInput(equation, emSize: emSize, preamble: preamble, package: package, path: path)
        let response: EmbeddedTypstEquationLayout = try await callEmbeddedTypst {
            typeset_typst_equation_layout(input.root, input.main, input.localPackages, input.packageCache, input.overlay)
        }
        guard response.ok else {
            throw TypstRenderError.commandFailed(response.message ?? "Typst could not set the equation.")
        }
        return EquationLayout(
            size: CGSize(width: response.width, height: response.height),
            items: response.items.map {
                EquationLayout.Item(text: $0.text, path: Self.path(fromSVG: $0.path), stroke: $0.stroke)
            }
        )
        #else
        throw TypstRenderError.commandFailed("Setting an equation requires embedded Typst.")
        #endif
    }

    /// `equation` as a PDF and an SVG of nothing else, with its code inside
    /// both. The arguments are those of `equationLayout`.
    ///
    /// The code comes with `preamble` only if the equation needs it: the rest
    /// of a document has no business in a picture of one of its equations.
    public func equationFiles(
        _ equation: String, emSize: CGFloat, preamble: String = "", package: DocumentPackage? = nil, path: String = "main.typ"
    ) async throws -> EquationFiles {
        #if canImport(TypesetLang)
        var code = EquationCode(typst: equation)
        if !preamble.allSatisfy(\.isWhitespace) {
            let here = try await equationLayout(equation, emSize: emSize, preamble: preamble, package: package, path: path)
            let alone = try? await equationLayout(equation, emSize: emSize)
            if alone != here { code.preamble = preamble }
        }
        let input = try equationInput(
            equation, emSize: emSize, preamble: preamble, package: package, path: path, attaching: code.file
        )
        let pdf: EmbeddedTypstRenderResponse = try await callEmbeddedTypst {
            typeset_typst_compile_pdf(input.root, input.main, input.localPackages, input.packageCache, input.overlay)
        }
        let plain = try equationInput(equation, emSize: emSize, preamble: preamble, package: package, path: path)
        let svg: EmbeddedTypstRenderResponse = try await callEmbeddedTypst {
            typeset_typst_compile_svg(plain.root, plain.main, plain.localPackages, plain.packageCache, plain.overlay)
        }
        guard pdf.ok, svg.ok, let data = pdf.pdfBase64.flatMap({ Data(base64Encoded: $0) }), let page = svg.pages.first else {
            throw TypstRenderError.commandFailed(
                (pdf.ok ? svg : pdf).failureMessage(fallback: "Typst could not set the equation.")
            )
        }
        return EquationFiles(code: code, pdf: data, svg: Data(code.embedded(inSVG: page).utf8))
        #else
        throw TypstRenderError.commandFailed("Setting an equation requires embedded Typst.")
        #endif
    }

    #if canImport(TypesetLang)
    private struct EquationInput {
        var root: String
        var main: String
        var localPackages: String
        var packageCache: String
        var overlay: String
    }

    /// What to compile for a page with only `equation` on it.
    private func equationInput(
        _ equation: String, emSize: CGFloat, preamble: String, package: DocumentPackage?, path: String,
        attaching attachment: String? = nil
    ) throws -> EquationInput {
        // Beside the document's file, where a relative import is looked up.
        let folder = (path as NSString).deletingLastPathComponent
        let main = (folder as NSString).appendingPathComponent(".typeset-equation.typ")
        // From the root, or its name would have the folder in it.
        let attach = attachment.map { text in
            let bytes = Data(text.utf8).map(String.init).joined(separator: ",")
            return """
                #std.pdf.attach("/\(EquationCode.fileName)", std.bytes((\(bytes),)), relationship: "source", \
                mime-type: "text/plain", description: "The equation in Typst")
                """
        } ?? ""
        // The spaces make it a block, and the line breaks end any comment.
        let source = """
            \(preamble)
            #set page(width: auto, height: auto, margin: 2pt, fill: none, header: none, footer: none)
            #set text(size: \(emSize)pt)
            \(attach)
            $
            \(equation)
            $
            """
        // Never written to disk, where another equation might be read instead.
        var overlay = [OverlayEntry(path: main, data_base64: Data(source.utf8).base64EncodedString())]
        // An empty folder of its own: Typst looks through all of the root for
        // fonts, which in the temporary folder itself can take seconds.
        var root = FileManager.default.temporaryDirectory.appending(path: "TypesetEquation", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let package {
            if let folder = package.onDiskRootURL {
                root = folder
                overlay += Self.overlay(for: package)
            } else {
                root = try previewWorkspace.sync(package: package)
            }
        }
        let storage = try TypstPackageStorage.appSupportStorage()
        try storage.createDirectories()
        return EquationInput(
            root: root.path, main: main, localPackages: storage.localPackagesURL.path,
            packageCache: storage.packageCacheURL.path,
            overlay: String(decoding: try JSONEncoder().encode(overlay), as: UTF8.self)
        )
    }
    #endif

    /// The path data `typeset_typst_equation_layout` writes: M, L, Q, C and Z.
    private static func path(fromSVG data: String) -> CGPath {
        let path = CGMutablePath()
        var rest = Substring(data)
        while let command = rest.popFirst() {
            let numbers = rest.prefix { !$0.isLetter }
            rest = rest[numbers.endIndex...]
            let values = numbers.split(separator: " ").compactMap { Double($0) }
            let points = stride(from: 0, to: values.count - 1, by: 2).map { CGPoint(x: values[$0], y: values[$0 + 1]) }
            switch (command, points.count) {
            case ("M", 1): path.move(to: points[0])
            case ("L", 1): path.addLine(to: points[0])
            case ("Q", 2): path.addQuadCurve(to: points[1], control: points[0])
            case ("C", 3): path.addCurve(to: points[2], control1: points[0], control2: points[1])
            case ("Z", _): path.closeSubpath()
            default: break
            }
        }
        return path.copy() ?? path
    }

    public func exportPDF(package: DocumentPackage, to outputURL: URL) async throws {
        guard let mainPath = package.mainTypstPath else { throw TypstRenderError.noMainFile }

        #if canImport(TypesetLang)
        let input = try compileInput(for: package) { try TemporaryPackageWriter().write(package: package) }
        defer { if let mirror = input.mirror { try? FileManager.default.removeItem(at: mirror) } }

        let packageStorage = try TypstPackageStorage.appSupportStorage()
        try packageStorage.createDirectories()

        let response: EmbeddedTypstRenderResponse = try await callEmbeddedTypst {
            typeset_typst_compile_pdf(
                input.root,
                mainPath,
                packageStorage.localPackagesURL.path,
                packageStorage.packageCacheURL.path,
                input.overlayJSON
            )
        }
        guard response.ok else {
            throw TypstRenderError.commandFailed(response.failureMessage(fallback: "Typst export failed."))
        }
        guard let encodedPDF = response.pdfBase64,
              let data = Data(base64Encoded: encodedPDF) else {
            throw TypstRenderError.commandFailed("Typst export did not produce PDF data.")
        }
        try data.write(to: outputURL)
        #elseif os(macOS)
        let workspace = try TemporaryPackageWriter().write(package: package)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let inputURL = workspace.appending(path: mainPath)
        let command = TypstToolLocator().typstCommand()
        let packageStorage = try TypstPackageStorage.appSupportStorage()
        try packageStorage.createDirectories()

        try runTypst(
            command: command,
            arguments: [
                "compile",
                "--root", workspace.path,
            ] + Self.fontArguments(projectRoot: workspace) + packageStorage.compileArguments + [
                inputURL.path,
                outputURL.path,
            ],
            fallbackErrorMessage: "Typst export failed."
        )
        #else
        throw TypstRenderError.commandFailed("PDF export currently requires the bundled Typst command-line tool on macOS.")
        #endif
    }

    #if canImport(TypesetLang)
    /// Where the embedded compiler reads a package from.
    private struct CompileInput: Sendable {
        /// The Typst project root on disk.
        var root: String
        /// JSON array of in-memory files that take precedence over `root`;
        /// `nil` when everything the compile needs is on disk.
        var overlayJSON: String?
        /// A mirror created for this compile, for the caller to dispose of
        /// as it sees fit; `nil` when the compile reads the real folder.
        var mirror: URL?
    }

    private struct OverlayEntry: Encodable {
        var path: String
        var data_base64: String
    }

    /// Compiles a package straight out of the folder it was loaded from,
    /// overlaying only the files whose bytes may differ from disk: the Typst
    /// sources (the editor's live text, which the folder write-through and the
    /// document autosave trail) and anything the session added or changed.
    /// Images, fonts, and data are read by the compiler from where they
    /// already are, so nothing large is copied per compile. A package with no
    /// folder — a new document, a QuickLook wrapper — is mirrored with
    /// `makeMirror` instead.
    private func compileInput(
        for package: DocumentPackage,
        mirror makeMirror: () throws -> URL
    ) throws -> CompileInput {
        guard let root = package.onDiskRootURL else {
            let mirror = try makeMirror()
            return CompileInput(root: mirror.path, overlayJSON: nil, mirror: mirror)
        }
        let json = String(decoding: try JSONEncoder().encode(Self.overlay(for: package)), as: UTF8.self)
        return CompileInput(root: root.path, overlayJSON: json, mirror: nil)
    }

    private static func overlay(for package: DocumentPackage) -> [OverlayEntry] {
        package.files
            .filter { $0.isTypstSource || package.changedPaths.contains($0.path) }
            .map { OverlayEntry(path: $0.path, data_base64: $0.data.base64EncodedString()) }
    }

    private func callEmbeddedTypst<Response: Decodable & Sendable>(
        _ body: @escaping @Sendable () -> UnsafeMutablePointer<CChar>?
    ) async throws -> Response {
        try await EmbeddedRustWorkQueue.rendering.run {
            // Before the first compile, which is when the font book is built.
            TypstBundledFonts.installOnce()
            guard let pointer = body() else {
                throw TypstRenderError.commandFailed("Embedded Typst returned no response.")
            }
            defer { typeset_lang_string_free(pointer) }
            let json = String(cString: pointer)
            guard let data = json.data(using: .utf8),
                  let response = try? JSONDecoder().decode(Response.self, from: data) else {
                throw TypstRenderError.commandFailed(json.isEmpty ? "Embedded Typst returned an invalid response." : json)
            }
            return response
        }
    }

    private func previewSourceRect(from rect: EmbeddedTypstSourceRect, package: DocumentPackage) -> PreviewSourceRect? {
        guard package.files.contains(where: { $0.path == rect.file }) else { return nil }
        let text = package.text(for: rect.file)
        let start = Self.utf16Offset(forUTF8Offset: rect.startUTF8, in: text)
        let end = Self.utf16Offset(forUTF8Offset: rect.endUTF8, in: text)
        return PreviewSourceRect(
            page: rect.page,
            x: rect.x,
            y: rect.y,
            width: rect.width,
            height: rect.height,
            range: SourceRange(path: rect.file, start: start, end: max(start, end))
        )
    }

    private static func utf16Offset(forUTF8Offset offset: Int, in text: String) -> Int {
        let utf8 = text.utf8
        let clamped = min(max(0, offset), utf8.count)
        var utf8Index = utf8.index(utf8.startIndex, offsetBy: clamped)
        while utf8Index > utf8.startIndex && String.Index(utf8Index, within: text) == nil {
            utf8Index = utf8.index(before: utf8Index)
        }
        guard let stringIndex = String.Index(utf8Index, within: text),
              let utf16Index = stringIndex.samePosition(in: text.utf16) else {
            return text.utf16.count
        }
        return text.utf16.distance(from: text.utf16.startIndex, to: utf16Index)
    }
    #endif

    #if os(macOS)
    /// Where the command-line compiler should look for fonts: the project, for
    /// parity with the embedded compiler, which picks up font files anywhere in
    /// it automatically, and the fonts the app bundles.
    private static func fontArguments(projectRoot: URL) -> [String] {
        var arguments = ["--font-path", projectRoot.path]
        if let bundled = TypstBundledFonts.directoryURL {
            arguments += ["--font-path", bundled.path]
        }
        return arguments
    }

    private func runTypst(command: TypstCommand, arguments: [String], fallbackErrorMessage: String) throws {
        let process = Process()
        process.executableURL = command.executableURL
        process.arguments = command.argumentsPrefix + arguments

        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = pipe

        try process.run()
        // Drain the pipe before waiting, not after: a pipe holds only so much
        // (64 KB), and a compiler with more diagnostics than that blocks on
        // its write while we block on its exit. Reading to end-of-file returns
        // once the child has closed both streams, which is when it exits.
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let message = String(decoding: output, as: UTF8.self)
            throw TypstRenderError.commandFailed(message.isEmpty ? fallbackErrorMessage : message)
        }
    }
    #endif
}

#if canImport(TypesetLang)
private struct EmbeddedTypstEquationLayout: Decodable, Sendable {
    struct Item: Decodable, Sendable {
        var text: String
        var path: String
        var stroke: Double
    }

    var ok: Bool
    var message: String?
    var width: Double
    var height: Double
    var items: [Item]
}

private struct EmbeddedTypstRenderResponse: Decodable, Sendable {
    var ok: Bool
    var message: String?
    var pages: [String]
    var pdfBase64: String?
    var html: String?
    var diagnostics: [EmbeddedTypstDiagnostic]
    var sourceRects: [EmbeddedTypstSourceRect]

    enum CodingKeys: String, CodingKey {
        case ok
        case message
        case pages
        case pdfBase64 = "pdf_base64"
        case html
        case diagnostics
        case sourceRects = "source_rects"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ok = try container.decode(Bool.self, forKey: .ok)
        message = try container.decodeIfPresent(String.self, forKey: .message)
        pages = try container.decodeIfPresent([String].self, forKey: .pages) ?? []
        pdfBase64 = try container.decodeIfPresent(String.self, forKey: .pdfBase64)
        html = try container.decodeIfPresent(String.self, forKey: .html)
        diagnostics = try container.decodeIfPresent([EmbeddedTypstDiagnostic].self, forKey: .diagnostics) ?? []
        sourceRects = try container.decodeIfPresent([EmbeddedTypstSourceRect].self, forKey: .sourceRects) ?? []
    }

    /// All diagnostics formatted as `file:line:column: severity: message` lines,
    /// regardless of `ok` — so warnings can be surfaced on a successful compile.
    var diagnosticsMessage: String {
        diagnostics
            .map { "\($0.file):\($0.line):\($0.column): \($0.severity): \($0.message)" }
            .joined(separator: "\n")
    }

    func failureMessage(fallback: String) -> String {
        if let message, !message.isEmpty {
            return message
        }
        return diagnosticsMessage.isEmpty ? fallback : diagnosticsMessage
    }
}

private struct EmbeddedTypstDiagnostic: Decodable, Sendable {
    var file: String
    var line: Int
    var column: Int
    var severity: String
    var message: String
}

private struct EmbeddedTypstSourceRect: Decodable, Sendable {
    var page: Int
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var file: String
    var startUTF8: Int
    var endUTF8: Int

    enum CodingKeys: String, CodingKey {
        case page
        case x
        case y
        case width
        case height
        case file
        case startUTF8 = "start_utf8"
        case endUTF8 = "end_utf8"
    }
}
#endif

public struct SVGPreviewPageLoader: Sendable {
    public init() {}

    public func loadPages(from directory: URL, fileManager: FileManager = .default) throws -> [String] {
        let pageURLs = try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )
        .filter { $0.pathExtension == "svg" && $0.lastPathComponent.hasPrefix("preview-page-") }
        .sorted { lhs, rhs in
            pageNumber(in: lhs) < pageNumber(in: rhs)
        }

        let pages = try pageURLs.map { url in
            try String(contentsOf: url, encoding: .utf8)
        }

        guard !pages.isEmpty else {
            throw TypstRenderError.commandFailed("Typst preview did not produce any SVG pages.")
        }

        return pages
    }

    private func pageNumber(in url: URL) -> Int {
        let name = url.deletingPathExtension().lastPathComponent
        guard let value = name.split(separator: "-").last, let page = Int(value) else {
            return Int.max
        }
        return page
    }
}

public struct TypstPackageStorage: Equatable, Sendable {
    public var localPackagesURL: URL
    public var packageCacheURL: URL

    public init(localPackagesURL: URL, packageCacheURL: URL) {
        self.localPackagesURL = localPackagesURL
        self.packageCacheURL = packageCacheURL
    }

    public static func appSupportStorage(fileManager: FileManager = .default) throws -> TypstPackageStorage {
        guard let applicationSupportURL = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw TypstRenderError.packageStorageUnavailable
        }

        let root = applicationSupportURL
            .appending(path: "Typeset", directoryHint: .isDirectory)
            .appending(path: "Typst", directoryHint: .isDirectory)
            .appending(path: "Packages", directoryHint: .isDirectory)

        return TypstPackageStorage(
            localPackagesURL: root.appending(path: "local", directoryHint: .isDirectory),
            packageCacheURL: root.appending(path: "cache", directoryHint: .isDirectory)
        )
    }

    public var compileArguments: [String] {
        [
            "--package-path", localPackagesURL.path,
            "--package-cache-path", packageCacheURL.path,
        ]
    }

    public func createDirectories(fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(at: localPackagesURL, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: packageCacheURL, withIntermediateDirectories: true)
        TypstBundledPackages.seedOnce(cacheURL: packageCacheURL, fileManager: fileManager)
    }
}

public struct TypstCommand: Sendable {
    public var executableURL: URL
    public var argumentsPrefix: [String]
}

public struct TypstToolLocator: Sendable {
    public init() {}

    public func typstCommand() -> TypstCommand {
        if let bundled = Bundle.main.url(forResource: "typst", withExtension: nil),
           FileManager.default.isExecutableFile(atPath: bundled.path) {
            return TypstCommand(executableURL: bundled, argumentsPrefix: [])
        }

        if let override = ProcessInfo.processInfo.environment["TYPESET_TYPST_PATH"],
           FileManager.default.isExecutableFile(atPath: override) {
            return TypstCommand(executableURL: URL(fileURLWithPath: override), argumentsPrefix: [])
        }

        let localBuild = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appending(path: "Vendor/typst/target/release/typst")
        if FileManager.default.isExecutableFile(atPath: localBuild.path) {
            return TypstCommand(executableURL: localBuild, argumentsPrefix: [])
        }
        return TypstCommand(executableURL: URL(fileURLWithPath: "/usr/bin/false"), argumentsPrefix: [])
    }
}

public struct TemporaryPackageWriter: Sendable {
    public init() {}

    public func write(package: DocumentPackage) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "Typeset-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        for folder in package.allFolderPaths {
            let url = directory.appending(path: folder, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }

        for file in package.files {
            let url = directory.appending(path: file.path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try file.data.write(to: url)
        }

        return directory
    }
}

/// A persistent on-disk mirror of a package for repeated compiles of the same
/// document. Each `sync` writes only the files whose bytes differ from the
/// last sync and removes only files it previously wrote, so a recompile of a
/// package with large unchanged assets costs almost no I/O. The retained
/// `Data` values share copy-on-write storage with the package's own files, so
/// the mirror adds no meaningful memory.
///
/// Callers must not overlap a `sync` with a compile that is still reading the
/// returned directory; the preview pipeline runs one compile at a time.
public final class IncrementalPackageWorkspace: Sendable {
    private struct Mirror {
        var rootURL: URL?
        var writtenFiles: [String: Data] = [:]
        var writtenFolders: Set<String> = []
    }

    private let mirror = Mutex(Mirror())

    public init() {}

    public func sync(package: DocumentPackage) throws -> URL {
        try mirror.withLock { mirror in
            do {
                return try Self.sync(package: package, into: &mirror)
            } catch {
                // A sync that failed partway leaves a mirror that matches neither
                // the last package nor this one, and the bookkeeping can no longer
                // say which. Drop it, so the next sync starts from an empty
                // directory instead of failing the same way for the whole session.
                if let rootURL = mirror.rootURL {
                    try? FileManager.default.removeItem(at: rootURL)
                }
                mirror = Mirror()
                throw error
            }
        }
    }

    private static func sync(package: DocumentPackage, into mirror: inout Mirror) throws -> URL {
        let fileManager = FileManager.default
        let root: URL
        if let rootURL = mirror.rootURL, fileManager.fileExists(atPath: rootURL.path) {
            root = rootURL
        } else {
            root = fileManager.temporaryDirectory
                .appending(path: "Typeset-Preview-\(UUID().uuidString)", directoryHint: .isDirectory)
            try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
            mirror = Mirror(rootURL: root)
        }

        let folders = Set(package.allFolderPaths)
        let filePaths = Set(package.files.map(\.path))

        // Clear out what left the package before writing what joined it. A
        // path can change kind between syncs — a file `data` deleted and a
        // folder `data/` created, or a name that changed only in case on a
        // case-insensitive volume — and the newcomer cannot be created while
        // the old entry still sits in its place.
        for removed in Set(mirror.writtenFiles.keys).subtracting(filePaths) {
            try? fileManager.removeItem(at: root.appending(path: removed))
            mirror.writtenFiles[removed] = nil
        }
        for removed in mirror.writtenFolders.subtracting(folders).sorted(by: { $0.count > $1.count }) {
            try? fileManager.removeItem(at: root.appending(path: removed))
            mirror.writtenFolders.remove(removed)
        }

        for folder in folders.subtracting(mirror.writtenFolders).sorted(by: { $0.count < $1.count }) {
            try fileManager.createDirectory(
                at: root.appending(path: folder, directoryHint: .isDirectory),
                withIntermediateDirectories: true
            )
        }

        var nextWritten: [String: Data] = [:]
        nextWritten.reserveCapacity(package.files.count)
        for file in package.files {
            if mirror.writtenFiles[file.path] != file.data {
                let url = root.appending(path: file.path)
                try fileManager.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try file.data.write(to: url)
            }
            nextWritten[file.path] = file.data
        }

        mirror.writtenFiles = nextWritten
        mirror.writtenFolders = folders
        return root
    }

    deinit {
        if let rootURL = mirror.withLock({ $0.rootURL }) {
            try? FileManager.default.removeItem(at: rootURL)
        }
    }
}
