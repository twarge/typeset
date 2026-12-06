// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import SwiftUI
import TypesetCore
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

/// A Typeset document: a `.typeset` package, or a lone `.typ` file.
///
/// The document object lives on the main actor and holds the package as a
/// value. What crosses to the background, where files are read and written,
/// is a `Snapshot` — a plain value — so reading and writing never touch the
/// object itself.
@Observable
final class TypesetDocument: Document {
    nonisolated static let readableContentTypes: [UTType] = [.typesetPackage, .typstSource]
    nonisolated static let writableContentTypes: [UTType] = [.typesetPackage, .typstSource]

    /// The package as edited. Every change of value made here is an edit:
    /// see `noteEdit(restoring:)`. What the document system reads from disk
    /// arrives through `apply` instead, and is not one.
    var package: DocumentPackage {
        get { contents }
        set {
            let previous = contents
            contents = newValue
            // Session bookkeeping (the on-disk root, the changed paths) is
            // stored either way; only a change of value is an edit.
            guard previous != newValue else { return }
            noteEdit(restoring: previous)
        }
    }

    private var contents: DocumentPackage
    private(set) var openedContentType: UTType = .typesetPackage

    /// True once the file's contents have arrived in `apply`, or once the
    /// document has been asked to save what it started with.
    private var isLoaded = false
    /// Set when the document was found to have no file behind it: it is a
    /// new one, and what it started with is its content.
    @ObservationIgnored private var isKnownNew = false

    /// Where the document lives, when the system made it for a file.
    @ObservationIgnored private let configuration: URLDocumentConfiguration?

    /// The file's location; nil until a new document is first saved. Follows
    /// a rename or a move.
    var fileURL: URL? { configuration?.fileURL }

    /// The document system's undo manager, handed over by the editor. An
    /// observable document is not marked edited by being changed; registering
    /// with this is what does it.
    @ObservationIgnored weak var undoManager: UndoManager?

    /// The document the system asks for, for a new file or an existing one.
    /// Which of the two it is cannot be told here — on macOS the URL of an
    /// existing file may not be set yet, and iOS makes a new document for a
    /// URL nothing has been written to — so it starts with what a new
    /// document holds, and `isReady` keeps that out of sight until it is
    /// known to be right.
    init(configuration: URLDocumentConfiguration) {
        self.configuration = configuration
        contents = Self.newPackage()
    }

    /// What a new document opens with: the sample, or an empty main file,
    /// per the setting.
    private static func newPackage() -> DocumentPackage {
        let includesSample = UserDefaults.standard.bool(forKey: "newDocument.includesSampleContent")
        let files = includesSample ? DocumentPackage.defaultFiles() : DocumentPackage.emptyFiles()
        return try! DocumentPackage(files: files)
    }

    /// Whether `package` is the document's real content. False from the
    /// moment a document is made for an existing file until that file has
    /// been read; the editor is not built before then, or it would open on
    /// the new-document sample, compile it, and restore its view state
    /// against the wrong text.
    var isReady: Bool {
        if isLoaded || isKnownNew { return true }
        guard hasFileOnDisk else {
            isKnownNew = true
            return true
        }
        return false
    }

    private var hasFileOnDisk: Bool {
        guard let fileURL else { return false }
        let didAccess = fileURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess { fileURL.stopAccessingSecurityScopedResource() }
        }
        return FileManager.default.fileExists(atPath: fileURL.path)
    }

    // MARK: Edits

    /// Records a change to the package with the document system.
    ///
    /// A change is registered as an undo that puts the previous package
    /// back, as the document binding of a `FileDocument` did. On macOS the
    /// editor suspends undo registration around changes that must not be
    /// undone this way — typing, which the text view registers itself, and
    /// view state — and those still have to mark the document edited so
    /// that they are saved.
    private func noteEdit(restoring previous: DocumentPackage) {
        guard let undoManager else { return }
        if undoManager.isUndoRegistrationEnabled {
            undoManager.registerUndo(withTarget: self) { document in
                document.package = previous
            }
        } else {
            #if os(macOS)
            NSDocumentController.shared.documents
                .first { $0.undoManager === undoManager }?
                .updateChangeCount(.changeDone)
            #endif
        }
    }

    // MARK: Reading and writing

    /// Everything that goes to or comes from disk.
    nonisolated struct Snapshot: Sendable {
        var package: DocumentPackage
        var contentType: UTType
        /// Where the document is saved now, for a save: the files this
        /// session never changed are taken from there.
        var savedURL: URL?

        init(package: DocumentPackage, contentType: UTType, savedURL: URL?) {
            self.package = package
            self.contentType = contentType
            self.savedURL = savedURL
        }

        init(reading file: FileWrapper, contentType: UTType) throws {
            self.contentType = contentType
            savedURL = nil
            if contentType.conforms(to: .typstSource) {
                let name = file.preferredFilename ?? "main.typ"
                // A wrapper that cannot produce its bytes (an unmaterialized iCloud
                // item, a failed lazy read) must fail the open. Substituting empty
                // content would present a blank document whose next autosave
                // erases the real file.
                guard let data = file.regularFileContents else {
                    throw TypesetPackageError.unreadableFile(name)
                }
                package = try DocumentPackage(
                    files: [PackageFile(path: name, data: data)],
                    compileTargetPath: name
                )
                package.recordLoadedBaseline()
            } else {
                package = try DocumentPackage(fileWrapper: file)
            }
        }
    }

    nonisolated func reader(
        configuration: sending ReadConfiguration
    ) -> sending FileWrapperDocumentReader<Snapshot> {
        let contentType = configuration.contentType
        return FileWrapperDocumentReader(configuration) { file in
            try Snapshot(reading: file, contentType: contentType)
        }
    }

    /// The file as read: when the document opens, and again whenever the
    /// document system re-reads it (Revert, a restored version, a change
    /// made elsewhere). Not an edit, so it goes around `package`.
    func apply(snapshot: sending Snapshot, previous: sending Snapshot?) async throws {
        contents = snapshot.package
        openedContentType = snapshot.contentType
        isLoaded = true
    }

    func snapshot(contentType: UTType) async throws -> sending Snapshot {
        if !isLoaded {
            // Asked to save before anything was read. For a new document
            // that is how it comes to exist (iOS saves one straight away),
            // and what it started with is what to write. With a file there,
            // the read is still on its way: handing out the new-document
            // content now would write it over the real one.
            if !isKnownNew, hasFileOnDisk {
                throw TypesetPackageError.unreadableFile(fileURL?.lastPathComponent ?? "document")
            }
            isKnownNew = true
            isLoaded = true
        }
        // Refuse to persist a package that would erase content this session
        // never edited — the in-memory copy evidently no longer reflects what
        // was read from disk.
        try contents.validateForSaving()
        return Snapshot(package: contents, contentType: contentType, savedURL: fileURL)
    }

    nonisolated func writer(configuration: sending WriteConfiguration) -> sending Writer {
        Writer()
    }

    /// Writes a snapshot as a `.typeset` package or a lone `.typ` file.
    ///
    /// A writer of its own rather than `FileWrapperDocumentWriter`, which is
    /// given no wrapper for what is already on disk and so writes every
    /// file of a package from memory on every save. This one reads the saved
    /// package itself and reuses its wrappers for the files the session
    /// never changed: those are taken from disk (linked where the system
    /// allows it, copied where it does not), so an unchanged file can never
    /// be replaced by a stale in-memory copy, and the symbolic links a user
    /// put in the bundle survive.
    nonisolated struct Writer: DocumentWriter {
        @concurrent
        func write(
            snapshot: sending Snapshot, to destination: sending URL, previous: sending Snapshot?,
            progress: consuming Subprogress
        ) async throws {
            // Reported as one step, finished when the document is in place.
            let reporter = progress.start(totalCount: 1)
            // On iOS the destination is the document itself, and replacing
            // it takes its extended attributes (the user's tags) with it.
            let attributes = ExtendedAttributes(of: destination)
            let package = snapshot.package

            if snapshot.contentType.conforms(to: .typstSource),
               let compileTargetPath = package.mainTypstPath,
               let file = package.files.first(where: { $0.path == compileTargetPath }) {
                try file.data.write(to: destination, options: .atomic)
            } else {
                let saved = snapshot.savedURL.flatMap { try? FileWrapper(url: $0) }
                let wrapper = package.fileWrapper(reusingUnchangedFilesFrom: saved)
                wrapper.preferredFilename = saved?.preferredFilename ?? "Untitled.typeset"
                try wrapper.write(
                    to: destination,
                    options: .atomic,
                    originalContentsURL: saved == nil ? nil : snapshot.savedURL
                )
            }

            attributes.apply(to: destination)
            reporter.complete(count: 1)
        }
    }
}

/// The extended attributes of a file or package, to carry across a save
/// that replaces it. Best effort: one that cannot be read or set is left out.
nonisolated private struct ExtendedAttributes {
    private var values: [String: Data] = [:]

    /// Every extended attribute of the item at `url`; none if nothing is there.
    init(of url: URL) {
        values = url.withUnsafeFileSystemRepresentation { path -> [String: Data] in
            guard let path else { return [:] }
            let length = listxattr(path, nil, 0, 0)
            guard length > 0 else { return [:] }
            var names = [CChar](repeating: 0, count: length)
            guard listxattr(path, &names, length, 0) == length else { return [:] }
            var attributes: [String: Data] = [:]
            for bytes in names.split(separator: 0) {
                let name = String(decoding: bytes.map(UInt8.init(bitPattern:)), as: UTF8.self)
                let size = getxattr(path, name, nil, 0, 0, 0)
                guard size >= 0 else { continue }
                var value = Data(count: size)
                let read = value.withUnsafeMutableBytes {
                    getxattr(path, name, $0.baseAddress, size, 0, 0)
                }
                if read == size { attributes[name] = value }
            }
            return attributes
        }
    }

    func apply(to url: URL) {
        guard !values.isEmpty else { return }
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return }
            for (name, value) in values {
                _ = value.withUnsafeBytes {
                    setxattr(path, name, $0.baseAddress, value.count, 0, 0)
                }
            }
        }
    }
}

/// The document's window content: the workspace once the document's content
/// is in hand, and nothing to edit until then.
struct TypesetDocumentView: View {
    let document: TypesetDocument
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        // Handed over here rather than in `onAppear`: the workspace changes
        // the document as it appears, and a child appears before its parent.
        let _ = (document.undoManager = undoManager)
        if document.isReady {
            TypesetWorkspaceView(document: document)
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// A compiled PDF, for the export panel.
final class PDFExportDocument: WritableDocument, Sendable {
    nonisolated static let writableContentTypes: [UTType] = [.pdf]

    nonisolated let data: Data

    nonisolated init(data: Data = Data()) {
        self.data = data
    }

    nonisolated func writer(
        configuration: sending WriteConfiguration
    ) -> sending FileWrapperDocumentWriter<Data> {
        FileWrapperDocumentWriter(configuration) { data, _ in
            FileWrapper(regularFileWithContents: data)
        }
    }

    func snapshot(contentType: UTType) async throws -> sending Data {
        data
    }
}
