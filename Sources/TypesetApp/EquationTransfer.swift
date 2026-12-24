// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import SwiftUI
import TypesetCore
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

extension UTType {
    /// `EquationCode.file`, for Typeset's own editor and equation pad. Not a
    /// kind of text: an app that takes both text and pictures would take it.
    nonisolated static let typesetEquation = UTType(exportedAs: "com.twarge.typeset.equation", conformingTo: .data)
}

/// Equations on their way between Typeset and other apps, by dragging or by
/// copying. Other apps get a PDF or an SVG; each has the code inside.
enum EquationTransfer {
    /// What an equation can be found in, best first. Text could be anything,
    /// so it counts only where nothing but an equation makes sense.
    nonisolated static let pictureTypes: [UTType] = [.typesetEquation, .pdf, .svg]
    static let padTypes: [UTType] = pictureTypes + [.fileURL, .utf8PlainText, .plainText]

    /// The equation in `data`; nil if it is only a picture.
    nonisolated static func code(in data: Data, of type: UTType) -> EquationCode? {
        switch type {
        case .typesetEquation: String(data: data, encoding: .utf8).flatMap { EquationCode(file: $0) }
        case .pdf: EquationCode(pdf: data)
        case .svg: EquationCode(svg: data)
        case .utf8PlainText, .plainText: String(data: data, encoding: .utf8).flatMap { EquationCode(pasted: $0) }
        case .fileURL: URL(dataRepresentation: data, relativeTo: nil).flatMap { code(inFileAt: $0) }
        default: nil
        }
    }

    private nonisolated static func code(inFileAt url: URL) -> EquationCode? {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        guard let type = UTType(filenameExtension: url.pathExtension), [.pdf, .svg].contains(type),
              let data = try? Data(contentsOf: url) else { return nil }
        return code(in: data, of: type)
    }

    /// The first equation in any of `providers`.
    static func code(from providers: [NSItemProvider], types: [UTType]) async -> EquationCode? {
        for provider in providers {
            for type in types where provider.hasItemConformingToTypeIdentifier(type.identifier) {
                let data: Data? = await withCheckedContinuation { continuation in
                    _ = provider.loadDataRepresentation(for: type) { data, _ in continuation.resume(returning: data) }
                }
                if let data, let code = code(in: data, of: type) { return code }
            }
        }
        return nil
    }

    /// `code` as it has to be written where `range` of `text` is.
    static func insertion(_ code: EquationCode, in text: String, replacing range: NSRange, syntax: SourceSyntax) -> String {
        TypstInsertion.text(
            forEquation: code.typst, in: text, replacing: range,
            context: syntax == .typst ? TypstInsertionContext(in: text, at: range.location) : .literal
        )
    }

    private static let fileName = "Equation"

    #if os(macOS)

    /// The first equation on `pasteboard`.
    static func code(on pasteboard: NSPasteboard, types: [UTType] = pictureTypes) -> EquationCode? {
        for type in types {
            if let data = pasteboard.data(forType: NSPasteboard.PasteboardType(type.identifier)),
               let code = code(in: data, of: type) { return code }
        }
        return nil
    }

    /// `files` for a pasteboard. `asFile` adds it as a file on disk, which is
    /// what Finder, browsers and most chat apps take.
    static func pasteboardItem(for files: EquationFiles, asFile: Bool) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setData(Data(files.code.file.utf8), forType: NSPasteboard.PasteboardType(UTType.typesetEquation.identifier))
        item.setData(files.pdf, forType: .pdf)
        item.setData(files.svg, forType: NSPasteboard.PasteboardType(UTType.svg.identifier))
        if asFile, let url = try? temporaryFile(files.pdf) { item.setString(url.absoluteString, forType: .fileURL) }
        return item
    }

    /// Whoever it is dropped on may read it at any time after, so it is left
    /// for the system to clear away.
    private static func temporaryFile(_ pdf: Data) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "TypesetDragExports", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "\(fileName).pdf", directoryHint: .notDirectory)
        try pdf.write(to: url)
        return url
    }

    static func copy(_ files: EquationFiles) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([pasteboardItem(for: files, asFile: false)])
    }

    static func copy(code: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
    }

    #else

    static func itemProvider(for files: EquationFiles) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = fileName
        // The PDF first: Files saves the first it is given.
        for (type, data) in [
            (UTType.pdf, files.pdf), (.svg, files.svg), (.typesetEquation, Data(files.code.file.utf8)),
        ] {
            provider.registerDataRepresentation(for: type, visibility: .all) { completion in
                completion(data, nil)
                return nil
            }
        }
        return provider
    }

    static func copy(_ files: EquationFiles) {
        UIPasteboard.general.setItemProviders([itemProvider(for: files)], localOnly: false, expirationDate: nil)
    }

    static func copy(code: String) { UIPasteboard.general.string = code }

    #endif
}

#if os(iOS) || os(macOS)
/// A typeset equation, which can be dragged out into the text or another app,
/// or copied.
struct EquationPicture: View {
    var layout: EquationLayout
    /// Nil until they are made, a moment after the equation.
    var files: EquationFiles?

    var body: some View {
        GeometryReader { geometry in
            // Never larger than it was set for being read.
            let size = layout.size
            let scale = min(1, geometry.size.width / size.width, geometry.size.height / size.height)
            Canvas { context, _ in
                context.scaleBy(x: scale, y: scale)
                context.fill(Path(layout.outline), with: .foreground)
            }
            .overlay { EquationDragSource(files: files, layout: layout) }
            .frame(width: size.width * scale, height: size.height * scale)
            .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
        }
        .accessibilityElement()
        .accessibilityLabel("Typeset equation")
        .accessibilityAction(named: "Copy") { files.map(EquationTransfer.copy) }
        .help("Drag into your document or another app")
    }
}

/// Starts the drag itself. SwiftUI's own puts only one kind of thing on the
/// Mac's pasteboard that other apps can count on, and on iPad doesn't say when
/// it ends.
private struct EquationDragSource {
    var files: EquationFiles?
    var layout: EquationLayout

    private func update(_ view: EquationDragView) {
        view.files = files
        view.layout = layout
    }
}
#endif

#if os(iOS)
extension EquationDragSource: UIViewRepresentable {
    func makeUIView(context: Context) -> EquationDragView { EquationDragView() }
    func updateUIView(_ view: EquationDragView, context: Context) { update(view) }
}

final class EquationDragView: UIView, UIDragInteractionDelegate, UIContextMenuInteractionDelegate {
    var files: EquationFiles?
    var layout: EquationLayout?
    /// The popover this is in, and the views it let touches through to.
    private var popover: (controller: UIPopoverPresentationController, passthroughViews: [UIView]?)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        addInteraction(UIContextMenuInteraction(delegate: self))
        let drag = UIDragInteraction(delegate: self)
        drag.isEnabled = true
        addInteraction(drag)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func dragInteraction(_ interaction: UIDragInteraction, itemsForBeginning session: any UIDragSession) -> [UIDragItem] {
        files.map { [UIDragItem(itemProvider: EquationTransfer.itemProvider(for: $0))] } ?? []
    }

    func dragInteraction(
        _ interaction: UIDragInteraction, previewForLifting item: UIDragItem, session: any UIDragSession
    ) -> UITargetedDragPreview? { preview }

    /// The editor is behind the popover, which would take the drop and do
    /// nothing with it.
    func dragInteraction(_ interaction: UIDragInteraction, sessionWillBegin session: any UIDragSession) {
        var responder: UIResponder? = self
        while let next = responder?.next {
            responder = next
            guard let controller = (next as? UIViewController)?.popoverPresentationController,
                  let behind = controller.presentingViewController.view else { continue }
            popover = (controller, controller.passthroughViews)
            controller.passthroughViews = [behind]
            return
        }
    }

    func dragInteraction(
        _ interaction: UIDragInteraction, session: any UIDragSession, didEndWith operation: UIDropOperation
    ) {
        popover?.controller.passthroughViews = popover?.passthroughViews
        popover = nil
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let files else { return nil }
        return UIContextMenuConfiguration(actionProvider: { _ in
            UIMenu(children: [
                UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { _ in
                    EquationTransfer.copy(files)
                },
                UIAction(title: String(localized: "Copy Typst Code"), image: UIImage(systemName: "curlybraces")) { _ in
                    EquationTransfer.copy(code: files.code.typst)
                },
            ])
        })
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
        highlightPreviewForItemWithIdentifier identifier: any NSCopying
    ) -> UITargetedPreview? { preview }

    /// The equation itself: this view is only a clear one over it.
    private var preview: UITargetedDragPreview? {
        guard let layout, bounds.width > 0, window != nil else { return nil }
        let scale = bounds.width / layout.size.width, margin: CGFloat = 8
        let frame = bounds.insetBy(dx: -margin, dy: -margin), color = UIColor.label.resolvedColor(with: traitCollection)
        let image = UIImageView(image: UIGraphicsImageRenderer(size: frame.size).image { renderer in
            let context = renderer.cgContext
            context.translateBy(x: margin, y: margin)
            context.scaleBy(x: scale, y: scale)
            context.setFillColor(color.cgColor)
            context.addPath(layout.outline)
            context.fillPath()
        })
        let parameters = UIDragPreviewParameters()
        parameters.backgroundColor = .systemBackground
        parameters.visiblePath = UIBezierPath(roundedRect: image.bounds, cornerRadius: margin)
        return UITargetedDragPreview(
            view: image, parameters: parameters,
            target: UIDragPreviewTarget(container: self, center: CGPoint(x: bounds.midX, y: bounds.midY))
        )
    }
}
#endif

#if os(macOS)
extension EquationDragSource: NSViewRepresentable {
    func makeNSView(context: Context) -> EquationDragView { EquationDragView() }

    func updateNSView(_ view: EquationDragView, context: Context) {
        update(view)
        view.window?.invalidateCursorRects(for: view)
    }
}

final class EquationDragView: NSView, NSDraggingSource {
    var files: EquationFiles?
    var layout: EquationLayout?
    private var isDragging = false

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { isDragging = false }

    override func mouseDragged(with event: NSEvent) {
        guard !isDragging, let files else { return }
        isDragging = true
        let item = NSDraggingItem(pasteboardWriter: EquationTransfer.pasteboardItem(for: files, asFile: true))
        item.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    override func resetCursorRects() {
        if files != nil { addCursorRect(bounds, cursor: .openHand) }
    }

    /// The equation in the color of text here, whatever it is in the files.
    private var image: NSImage? {
        guard let layout, bounds.width > 0 else { return nil }
        let appearance = effectiveAppearance, scale = bounds.width / layout.size.width
        return NSImage(size: bounds.size, flipped: true) { _ in
            appearance.performAsCurrentDrawingAppearance {
                guard let context = NSGraphicsContext.current?.cgContext else { return }
                context.scaleBy(x: scale, y: scale)
                context.setFillColor(NSColor.labelColor.cgColor)
                context.addPath(layout.outline)
                context.fillPath()
            }
            return true
        }
    }

    // MARK: Copying

    override func menu(for event: NSEvent) -> NSMenu? {
        guard files != nil else { return nil }
        let menu = NSMenu()
        menu.addItem(withTitle: String(localized: "Copy"), action: #selector(copyPicture), keyEquivalent: "").target = self
        menu.addItem(withTitle: String(localized: "Copy Typst Code"), action: #selector(copyCode), keyEquivalent: "").target = self
        return menu
    }

    @objc private func copyPicture() { files.map(EquationTransfer.copy) }
    @objc private func copyCode() { (files?.code.typst).map(EquationTransfer.copy(code:)) }
}
#endif
