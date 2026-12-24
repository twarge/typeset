// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import CryptoKit
import Darwin
import OSLog
import PhotosUI
import PDFKit
import SwiftUI
import TipKit
import TypesetCore
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
import QuickLookUI
#else
import UIKit
import QuickLook
#endif

/// Export-on-close has no window left to report into. Paths are the user's
/// own folder names, so they stay private in the unified log.
nonisolated private let exportLogger = Logger(subsystem: "com.twarge.typeset", category: "Export")

func typesetLSPDebug(_ message: @autoclosure () -> String) {
    #if DEBUG
    guard UserDefaults.standard.bool(forKey: "developer.lspDebugLogging") else { return }
    print("[Typeset LSP UI] \(message())")
    #endif
}

private struct ProseRangeSnapshot: Equatable {
    let source: String
    let ranges: [TypstProseRange]
}

private struct PendingSymbolRename: Identifiable {
    let id = UUID()
    let path: String
    let source: String
    let offset: Int
    let preparation: TypstRenamePreparation
}

private struct RenameSymbolSheet: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isNameFocused: Bool
    @State private var name: String

    let originalName: String
    let onRename: (String) -> Void

    init(originalName: String, onRename: @escaping (String) -> Void) {
        self.originalName = originalName
        self.onRename = onRename
        _name = State(initialValue: originalName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Rename Symbol")
                .font(.headline)

            TextField("Symbol Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($isNameFocused)
                .onSubmit(rename)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    dismiss()
                }
                Button("Rename") {
                    rename()
                }
                .buttonStyle(.borderedProminent)
                .disabled(trimmedName.isEmpty || trimmedName == originalName)
            }
        }
        .padding(20)
        .frame(minWidth: 360, idealWidth: 400, minHeight: 150)
        .onAppear {
            isNameFocused = true
        }
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func rename() {
        let newName = trimmedName
        guard !newName.isEmpty, newName != originalName else { return }
        onRename(newName)
        dismiss()
    }
}

/// The per-document services, created on first use (see `services`).
private final class WorkspaceServices {
    private(set) lazy var renderer = TypstRenderer()
    private(set) lazy var languageService: any TypstLanguageService = TypstLanguageServiceFactory.make()
    private(set) lazy var languageWorkspaceStore = LanguageWorkspaceStore()
}

struct TypesetWorkspaceView: View {
    var document: TypesetDocument
    /// Read live from the document: it follows a rename, a move and the
    /// first save.
    private var fileURL: URL? { document.fileURL }

    #if os(macOS)
    @Environment(\.undoManager) private var documentUndoManager
    // Settings is a window of its own on the Mac (the `Settings` scene).
    @Environment(\.openSettings) private var openSettings
    #else
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    #endif

    @State private var selectedPath: String = ""
    @State private var selectedFolderPath: String?
    @State private var sourceText: String = ""
    @State private var sourceCaretLocation = 0
    @State private var sourceSelectionRange = NSRange(location: 0, length: 0)
    @State private var selectionExpansionHistory: [NSRange] = []
    @State private var pendingSyntaxSelection: NSRange?
    @State private var selectionExpansionRequestID = UUID()
    @State private var previewPDF: PDFPreview?
    @State private var previewRevision = 0
    @State private var didForceInitialPreviewRecompile = false
    @State private var selectedRange: NSRange?
    @State private var selectedView: WorkspaceViewMode = .both
    @State private var exportDocument = PDFExportDocument()
    @State private var exportDefaultFilename = "Typeset Export.pdf"
    @State private var isExportPresented = false
    #if os(macOS)
    // Mirrors the AppKit chrome auto-hide state; drives the value-based
    // `.toolbar(_:for: .windowToolbar)` toggle and the toolbar background
    // visibility while distraction-free is on.
    @State private var distractionFreeChromeHidden = false
    #endif
    #if os(iOS) || os(visionOS)
    @State private var pdfShareItem: PDFShareItem?
    @State private var hasSeenIOSDistractionFreePointer = false
    @State private var isIOSDistractionFreePointerInRevealArea = false
    @State private var iosDistractionFreeLastHoverY: CGFloat?
    @State private var iosDistractionFreeHideTask: Task<Void, Never>?
    // Where the navigation chrome ends, in window coordinates: the workspace's
    // top edge, measured while the bar is showing. The distraction-free reveal
    // band and hide threshold derive from it instead of fixed bar heights.
    @State private var iosChromeBottomEdge: CGFloat = 0
    #endif
    @State private var isDrawSymbolPresented = false
    /// The expression it was opened on, if one was selected.
    @State private var drawSymbolSelection: MathExpression?
    @State private var drawSymbolContext = EquationContext()
    #if os(iOS)
    /// The button was tapped while the popover was on its way out.
    @State private var reopensDrawSymbol = false
    #endif
    /// Where the caret goes after a drawing's name is put in: a name picked
    /// from a list needs no completing.
    @State private var drawnInsertionEnd: Int?
    #if os(iOS)
    /// In compact width, sketching takes the keyboard's place instead of a
    /// popover's.
    @State private var isSketchKeyboardPresented = false
    #endif
    @State private var isLogPresented = false
    @State private var diagnosticRunID = UUID()
    @State private var isPreviewCompiling = false
    @State private var previewNeedsRefresh = false
    @State private var previewCompileTask: Task<Void, Never>?
    @State private var previewAutoRetriggerTask: Task<Void, Never>?
    @State private var isAutoPreviewEnabled = false
    // Bumped whenever a compile is superseded or stopped; an in-flight compile
    // whose token no longer matches has its result discarded.
    @State private var previewCompileToken = 0
    @State private var logEntries: [DiagnosticLogEntry] = []
    /// One-off messages that no compile produced — a failed save, a refused
    /// folder grant, a failed import. They used to share `logEntries`, where
    /// the next compile (a keystroke later) wiped them. Kept until the log is
    /// closed, which is the user having seen them.
    @State private var noticeEntries: [DiagnosticLogEntry] = []
    /// Notices that have already opened the log by themselves, so one that
    /// repeats (a save failing on every sync) doesn't keep reopening it.
    @State private var presentedNoticeKeys: Set<String> = []
    /// Identifies the newest export. Separate from `diagnosticRunID`: sharing
    /// it let a preview compile that started mid-export silently discard the
    /// export, and an export drop a compile's diagnostics.
    @State private var exportRunID = UUID()
    /// Cloud sync status for the folder's files — downloads in flight, their
    /// outcome, files left out — shown above the compile log and kept across
    /// compiles, unlike `logEntries`, which each run replaces.
    @State private var syncEntries: [DiagnosticLogEntry] = []
    /// The `syncEntries` row for each reported path, so a re-read of the
    /// folder updates a file's row instead of adding another.
    @State private var syncEntryIDs: [String: UUID] = [:]
    /// Downloads in flight, so a re-read does not request one twice.
    @State private var activeCloudDownloads: Set<String> = []
    /// When each file was last requested. A file the provider could not
    /// deliver is retried on every folder re-read, but re-reads come as
    /// often as the write-through saves (sub-second while typing), so a
    /// short floor keeps a dead entry from being hammered — and its row
    /// from flickering — while still catching a provider that recovers.
    @State private var cloudDownloadAttempts: [String: Date] = [:]
    private static let cloudDownloadRetryInterval: TimeInterval = 10
    @State private var sourceDiagnostics: [String: [TypstSourceDiagnostic]] = [:]
    @State private var sourceProseRanges: [String: ProseRangeSnapshot] = [:]
    @State private var documentSymbols: TypstDocumentSymbols = .empty
    @State private var completionItems: [TypstCompletionItem] = []
    @State private var selectedCompletionIndex = 0
    @State private var hoverInfo: TypstHoverInfo?
    @State private var signatureHelp: TypstSignatureHelp?
    @State private var referenceLocations: [TypstSourceLocation] = []
    @State private var codeActions: [TypstCodeAction] = []
    @State private var pendingSymbolRename: PendingSymbolRename?
    @State private var isManualLanguageHelpPresented = false
    /// What the help dismissed with Escape was about. Each stays hidden until
    /// the caret leaves it; see `dismissLanguageHelp`.
    @State private var dismissedHelpSubjects: Set<TypstHelpSubject> = []
    /// The error and warning popups dismissed with Escape or their close
    /// button. Each stays away until it is fixed or gone to on purpose; see
    /// `dismissCursorDiagnostic`.
    @State private var diagnosticDismissals = TypstDiagnosticDismissals()
    /// Where Next Issue or Previous Issue just put the caret. Help that pops
    /// up there would cover the issue gone to see, so it counts as dismissed;
    /// see `presentPassiveHelp`.
    @State private var issueNavigationLocation: Int?
    @State private var languageRequestID = UUID()
    @State private var languageRequestTask: Task<Void, Never>?
    @State private var languageSyncTask: Task<Void, Never>?
    @State private var pendingEditorState: PendingEditorState?
    @State private var editorStateSaveTask: Task<Void, Never>?
    @State private var previewRevealRequest: PreviewRevealRequest?
    // Editor scroll restore: a token + fraction handed to the editor to scroll
    // back to where the document was left; and a debounced save of live scrolls.
    @State private var scrollRestoreToken = 0
    @State private var scrollRestoreFraction = 0.0
    @State private var scrollRestoreSelection: NSRange?
    @State private var scrollRestoreReveal = false
    /// One-shot signal that the user invoked Find-in-Files (⌘⇧F): the sidebar
    /// switches to the Find tab and focuses the field, then resets it. Owned by
    /// the workspace so it survives the iOS sidebar inspector being torn down
    /// and re-created, where `.onChange` can't fire on a fresh mount.
    @State private var isFindActivationPending = false
    /// A one-shot Refs-tab activation carrying the label/symbol to filter.
    /// Like Find activation, it lives in the workspace so opening the iOS
    /// sidebar cannot lose the request while constructing a fresh view.
    @State private var pendingReferenceFilter: String?
    @State private var pendingScrollFraction: Double?
    @State private var scrollSaveTask: Task<Void, Never>?
    @State private var pendingPreviewViewport: PreviewViewport?
    @State private var previewViewportSaveTask: Task<Void, Never>?
    @State private var sourceEditorFocusRequest = 0
    @State private var commentToggleRequest = 0
    @State private var snippetInsertionToken = 0
    @State private var snippetInsertion: EditorSnippetInsertion?
    @State private var textReplacementToken = 0
    @State private var textReplacement: EditorTextReplacement?
    @State private var handledEditorRequests = HandledEditorRequests()
    @State private var pendingFileTreeEdit: FileTreeEditingTarget?
    @State private var isImporterPresented = false
    #if os(iOS) || os(visionOS)
    // A sheet on iPad and iPhone; the Mac opens its Settings window instead
    // (see `presentSettings`).
    @State private var isSettingsPresented = false
    #endif
    @State private var isFindReplacePresented = false
    @State private var findFocusRequest = 0
    @State private var findText = ""
    @State private var replaceText = ""
    @State private var findIsCaseSensitive = false
    @State private var findIsWholeWord = false
    @State private var findUsesRegularExpression = false
    @State private var didAutoExportPDFOnDisappear = false
    /// Whether the document has changed since it was opened. Until it has,
    /// the PDF beside it is left alone: opening a document is not a reason
    /// to rewrite its export.
    @State private var hasEditedSinceOpen = false
    @State private var livePDFExportTask: Task<Void, Never>?
    /// The PDF last written by the live export, so an unchanged compile
    /// does not write it again.
    @State private var lastLiveExportedPDF: Data?
    @State private var columnVisibility: NavigationSplitViewVisibility = .detailOnly
    @State private var isFileSidebarPresented = false
    #if os(iOS) || os(visionOS)
    /// Whether the file sidebar is up, as an inspector column in regular width
    /// or a sheet in compact. Stored rather than derived from
    /// `isFileSidebarPresented`: handed a computed binding, the inspector
    /// re-syncs it on every update and layout never settles.
    @State private var fileSidebarInspectorPresented = false
    @State private var fileSidebarSheetPresented = false
    /// False while a width change settles; see `fileSidebarHandoff()`.
    @State private var isFileSidebarSettled = false
    #endif
    @State private var loadedTypstDirectoryFileURL: URL?
    // Directory mode (a loose `.typ` opens its enclosing folder): we mirror
    // package changes back to the real folder on disk. The snapshots track what
    // we last wrote so the diff writes only changed files and removes only files
    // we manage — never unrelated files that exist on disk.
    @State private var diskFileSnapshot: [String: Int] = [:]
    @State private var diskFolderSnapshot: Set<String> = []
    /// Files and folders the write-through itself put on disk this session,
    /// as opposed to ones adopted from the folder. Only these may be removed
    /// without the package recording the removal — which is what lets undoing
    /// an in-app create take the file back off disk.
    @State private var writeThroughCreatedPaths: Set<String> = []
    @State private var directorySyncTask: Task<Void, Never>?
    // Live folder monitoring (macOS directory mode): reflect external changes in
    // the sidebar/editor and prompt on a true conflict for the open file.
    #if os(macOS)
    @State private var directoryWatcher: DirectoryWatcher?
    #endif
    @State private var externalReconcileTask: Task<Void, Never>?
    /// True while a folder re-read for the reconcile is running off the main
    /// actor. Requests that arrive meanwhile wait for it (`...RequestedDuringRead`)
    /// rather than starting a second read.
    @State private var isExternalReconcileReading = false
    @State private var externalReconcileRequestedDuringRead = false
    /// Bumped whenever this view writes the folder or re-baselines the
    /// snapshot. A re-read that began under an older value saw a disk state
    /// the snapshot no longer describes, so it is discarded and redone rather
    /// than mistaken for an external change.
    @State private var diskMirrorGeneration = 0
    @State private var pendingConflict: DiskConflict?
    /// The conflict a button already answered. The alert's dismissal runs its
    /// binding setter as well as the button's action, in an order SwiftUI does
    /// not promise; this is what keeps a dismissal that follows "Revert to
    /// Disk" from being read as "Keep My Version".
    @State private var answeredConflictID: UUID?
    /// Hash of the opened document's bytes the last time the editor and disk
    /// agreed (load, save echo, or a resolved conflict). The opened file is
    /// otherwise left to SwiftUI, which shows no live "changed on disk" prompt,
    /// so this lets the watcher tell a genuine external write (disk != baseline
    /// and disk != editor) from our own saves echoing back (disk == editor).
    @State private var managedFileDiskHash: Int?
    @AppStorage("workspace.splitBehavior") private var splitBehaviorRaw = SplitBehavior.sideBySide.rawValue
    @AppStorage("workspace.tallSplitThreshold") private var tallSplitThreshold = 1.12
    #if os(iOS) || os(visionOS)
    /// The code pane's share of the side-by-side split, as last dragged.
    @AppStorage("workspace.paneSplitFraction") private var paneSplitFraction = 0.5
    #endif
    @AppStorage("appearance.theme") private var themePreferenceRaw = ThemePreference.system.rawValue
    @AppStorage("sourceEditor.imageInsertTemplate") private var imageInsertTemplate = SourceEditorDropSnippet.defaultImageTemplate
    @AppStorage("sourceEditor.figureInsertTemplate") private var figureInsertTemplate = SourceEditorDropSnippet.defaultFigureTemplate
    @AppStorage("sourceEditor.tableInsertTemplate") private var tableInsertTemplate = SourceEditorDropSnippet.defaultTableTemplate
    @AppStorage("sourceEditor.showLineNumbers") private var showLineNumbers = false
    @AppStorage("sourceEditor.spellChecking") private var spellCheckingEnabled = true
    @AppStorage("sourceEditor.spellCheckingIgnoresCommands") private var spellCheckingIgnoresCommands = true
    @AppStorage("sourceEditor.updateReferencesOnRename") private var updateReferencesOnRename = true
    @AppStorage("export.autoPDFOnClose") private var autoExportPDFOnClose = false
    @AppStorage("export.keepPDFUpToDate") private var keepExportedPDFUpToDate = true
    @AppStorage("preview.renderWarmupDelay") private var previewRenderWarmupDelay = 0.5
    @AppStorage("preview.autoRetriggerDelay") private var previewAutoRetriggerDelay = 0.5
    // View > Preview in Separate Window. Only the Mac offers it; see
    // `isPreviewDetached`.
    @AppStorage("preview.separateWindow") private var previewInSeparateWindow = false
    #if os(macOS)
    // One-shot signals to the preview's own window and back; see
    // `DetachedPreviewPresenter`.
    @State private var detachedPreviewFocusRequest = 0
    @State private var documentWindowFocusRequest = 0
    #endif
    // The link button in the toolbar. The editor and the preview scroll each
    // other through `scrollSync`, a plain object: none of it is state of this
    // view, which is not evaluated as they scroll.
    @AppStorage("preview.syncScrolling") private var syncScrolling = true
    @State private var scrollSync = PreviewScrollSync()
    // No Settings UI for this; toggle with:
    //   defaults write com.twarge.app.typeset developer.lspDebugLogging -bool YES
    @AppStorage("developer.lspDebugLogging") private var lspDebugLoggingEnabled = false
    // Hold the caret-line error callout while its paragraph is being edited
    // (Settings > Editor). The line tint and underline still mark the error;
    // the message pops up once the caret leaves the paragraph.
    @AppStorage("editor.holdErrorPopupWhileEditing") private var holdErrorPopupWhileEditing = true
    // Signature help and documentation that pop up on their own as the caret
    // moves through code (Settings > Editor). Off leaves them to the context
    // menu's Show Function Help and Show Signature Help.
    @AppStorage("editor.showHelpAutomatically") private var showHelpAutomatically = true
    // While non-nil, the caret has stayed inside this paragraph since it was
    // last edited — its error callout is held back.
    @State private var activeEditParagraph: NSRange?
    @AppStorage("workspace.windowChrome") private var windowChromeRaw = WindowChromePreference.heavy.rawValue
    @AppStorage("workspace.distractionFreeWindowChrome") private var legacyDistractionFreeWindowChrome = false

    // SwiftUI re-creates this struct freely (the DocumentGroup closure re-runs
    // as the document changes), and plain stored services were re-created with
    // it: each copy got a new language session that had never been told the
    // workspace root or its files, and a renderer with an empty mirror. State
    // keeps the first box for the life of the document; the services inside
    // are lazy, so the boxes SwiftUI builds and throws away cost nothing.
    @State private var services = WorkspaceServices()
    private var renderer: TypstRenderer { services.renderer }
    private var languageService: any TypstLanguageService { services.languageService }
    private var languageWorkspaceStore: LanguageWorkspaceStore { services.languageWorkspaceStore }
    /// The language-workspace mirror of a document that has no file yet. One
    /// per window: every untitled document's compile target is "main.typ", so
    /// anything derived from the package would make them share a mirror.
    @State private var untitledLanguageDocumentID = "untitled-\(UUID().uuidString)"
    #if os(macOS)
    // Title-bar + toolbar height. In distraction-free the editor pane reaches
    // the top of the window (it ignores the top safe area), so this pins how
    // far down the code starts: the code never shifts as the toolbar
    // auto-hides. Outside distraction-free the panes start below the standard
    // toolbar and need no inset.
    private static let macOSDistractionFreeEditorTopInset: CGFloat = 52

    private var macOSEditorTopInset: CGFloat {
        isDistractionFreeWindowChrome ? Self.macOSDistractionFreeEditorTopInset : 0
    }

    /// The edges on which the panes run past the safe area: under the title
    /// bar in distraction-free, nowhere at the top otherwise. A value rather
    /// than an `if`, so switching modes doesn't rebuild the editor.
    private func macOSPaneBleedEdges(_ edges: Edge.Set) -> Edge.Set {
        isDistractionFreeWindowChrome ? edges : edges.subtracting(.top)
    }
    #endif
    #if os(iOS) || os(visionOS)
    private static let iosDistractionFreeHideDelay: UInt64 = 220_000_000
    #endif

    private var hasErrorLogs: Bool {
        logEntries.contains { $0.isError } || noticeEntries.contains { $0.isError }
    }

    var body: some View {
        let commands = commandSet
        workspace
            .focusedSceneValue(\.typesetCommands, commands)
            #if os(macOS)
            .background(AppAppearanceConfigurator(themePreference: themePreference))
            .background(SplitViewStateConfigurator())
            .background(DistractionFreeWindowChromeConfigurator(
                isEnabled: isDistractionFreeWindowChrome,
                onChromeHiddenChange: { distractionFreeChromeHidden = $0 }
            ))
            .background(DetachedPreviewPresenter(
                content: isPreviewDetached && selectedView != .source
                    ? AnyView(detachedPreview(commands: commands))
                    : nil,
                previewFocusRequest: detachedPreviewFocusRequest,
                previewRaiseRequest: previewRevealRequest?.id ?? 0,
                documentFocusRequest: documentWindowFocusRequest,
                onClose: {
                    // Closing the preview's window is hiding the preview.
                    if isPreviewDetached, selectedView != .source {
                        selectedView = .source
                    }
                }
            ))
            #endif
            .platformPreferredColorScheme(themePreference.colorScheme)
    }

    @ViewBuilder
    private var workspace: some View {
        #if os(macOS)
        // macOS keeps the multi-column layout — a single titlebar, sidebar inline.
        NavigationSplitView(columnVisibility: navigationColumnVisibility) {
            fileSidebar(dismissAfterSelect: false)
                .navigationTitle("Package")
                .navigationSplitViewColumnWidth(min: 140, ideal: 320, max: 480)
                // The sidebar toggle is owned by the sidebar column, so this only
                // takes effect here (not on the detail). The sidebar still toggles
                // from the View menu / ⌃⌘S (SidebarCommands).
                .toolbar(removing: .sidebarToggle)
        } detail: {
            detailContent
                .navigationSubtitle(documentSubtitle)
                .toolbar { workspaceToolbarContent }
                // Hide the whole window toolbar (title, items, background) while
                // distraction-free has auto-hidden. This is a *value* change rather
                // than a structural `if/else`, so the editor's NSScrollView isn't
                // torn down and rebuilt — which is what was snapping the scroll
                // position on each reveal/hide.
                .toolbar(macOSChromeHidden ? .hidden : .visible, for: .windowToolbar)
        }
        #else
        NavigationStack {
            detailContent
                .toolbar { workspaceToolbarContent }
                .toolbar(iosToolbarVisibility, for: .navigationBar)
                // The background respects the safe area, so its top edge is
                // wherever the navigation chrome ends. Only a measurement taken
                // with the bar showing says where that is.
                .background {
                    Color.clear
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            proxy.frame(in: .global).minY
                        } action: { chromeBottomEdge in
                            guard !shouldHideIOSDistractionFreeChrome else { return }
                            iosChromeBottomEdge = chromeBottomEdge
                        }
                }
                .onContinuousHover(coordinateSpace: .global) { phase in
                    handleIOSDistractionFreeHover(phase)
                }
                .overlay(alignment: .top) {
                    iosDistractionFreeRevealTouchTarget
                }
                .accessibleAnimation(.easeInOut(duration: 0.18), value: shouldHideIOSDistractionFreeChrome)
                .onChange(of: isDistractionFreeWindowChrome) { _, enabled in
                    handleIOSDistractionFreePreferenceChange(enabled)
                }
        }
        #endif
    }

    @ViewBuilder
    private var detailContent: some View {
        detailCore
            #if os(macOS)
            // Let the standard NavigationSplitView toolbar render — its unified
            // material extends the sidebar's vibrancy up into the title bar. Forcing
            // `.toolbarBackground(.bar)` painted a uniform bar that overrode that
            // sidebar-extending look, so we only push the background to `.hidden`
            // while distraction-free has auto-hidden, and leave it `.automatic`
            // (the system default) otherwise.
            .toolbarBackgroundVisibility(macOSChromeHidden ? .hidden : .automatic, for: .windowToolbar)
            #endif
            #if os(iOS) || os(visionOS)
            .sheet(isPresented: $isSettingsPresented) {
                WorkspaceSettingsPane(onDismiss: { isSettingsPresented = false })
            }
            #endif
            .sheet(item: $pendingSymbolRename) { request in
                RenameSymbolSheet(originalName: request.preparation.placeholder) { newName in
                    performSymbolRename(request, newName: newName)
                }
            }
            #if os(iOS) || os(visionOS)
            // The file sidebar is the system inspector in regular width, a
            // trailing column beside the panes (they narrow to make room), and
            // a sheet in compact width. The inspector would become a sheet by
            // itself there, but on iOS 27 that sheet sometimes fails to
            // present, and never comes back after a swipe dismisses it. Both
            // are applied inside the NavigationStack so the navigation bar and
            // its items keep spanning the window.
            #if !os(visionOS)
            .inspector(isPresented: $fileSidebarInspectorPresented) {
                iosFileSidebarInspector
            }
            #endif
            .sheet(isPresented: $fileSidebarSheetPresented) {
                iosFileSidebarInspector
            }
            .onChange(of: isFileSidebarPresented) {
                syncFileSidebarPresentation()
            }
            .task(id: isCompactWidth) { await fileSidebarHandoff() }
            .onChange(of: fileSidebarSheetPresented) { _, isPresented in
                // The sheet swiped away. The column has no way to close but
                // the Files button; what it writes back is its own doing
                // while the window resizes, before the width class changes.
                guard !isPresented, isFileSidebarSettled, usesFileSidebarSheet, isFileSidebarPresented else { return }
                setFileSidebarPresented(false)
            }
            #endif
            .fileExporter(
                isPresented: $isExportPresented,
                document: exportDocument,
                contentType: .pdf,
                defaultFilename: exportDefaultFilename
            ) { _ in }
            #if os(iOS) || os(visionOS)
            .sheet(item: $pdfShareItem) { item in
                PDFShareSheet(url: item.url)
            }
            #else
            .fileImporter(
                isPresented: $isImporterPresented,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true,
                onCompletion: handleImporterResult
            )
            #endif
            .onAppear {
                loadTypstDirectoryIfNeeded()
                #if os(macOS)
                requestExportOnCloseFolderAccessIfNeeded(userInitiated: false)
                #endif
                restoreSidebarState()
                if selectedPath.isEmpty {
                    select(document.package.selectedPath, restoringEditorState: true)
                }
                focusSourceEditor()
                syncLanguageServiceDebugLogging()
                syncLanguageServiceWorkspace()
                didForceInitialPreviewRecompile = false
                refreshPreview()
                applyScreenshotState()
            }
            .onChange(of: fileURL) { _, _ in
                flushPendingEditorState()
                flushPendingScrollFraction()
                flushPendingPreviewViewport()
                // Flush pending edits to the OLD folder before switching, then
                // stop so a later sync can't target the NEW document's folder.
                if let oldURL = loadedTypstDirectoryFileURL {
                    syncDirectoryToDisk(root: oldURL.deletingLastPathComponent().standardizedFileURL)
                }
                directorySyncTask?.cancel()
                directorySyncTask = nil
                pendingConflict = nil
                #if os(macOS)
                stopDirectoryWatcher()
                #endif
                cancelPreviewAutoRetrigger()
                loadedTypstDirectoryFileURL = nil
                didAutoExportPDFOnDisappear = false
                cancelLivePDFExport()
                hasEditedSinceOpen = false
                lastLiveExportedPDF = nil
                didForceInitialPreviewRecompile = false
                loadTypstDirectoryIfNeeded()
                #if os(macOS)
                requestExportOnCloseFolderAccessIfNeeded(userInitiated: false)
                #endif
                restoreSidebarState()
                focusSourceEditor()
                syncLanguageServiceDebugLogging()
                syncLanguageServiceWorkspace()
                refreshPreview()
            }
            .onChange(of: document.package) { previous, _ in
                // The document system swapped in its own read of the lone
                // .typ (Revert, a restored version): not an edit to mirror.
                if readoptFolderIfDocumentWasReplaced(previous: previous) { return }
                hasEditedSinceOpen = true
                reconcileViewStateWithPackage()
                // In directory mode, mirror the change back to the folder on disk.
                scheduleDirectorySync()
            }
            .onChange(of: selectedView) { _, newValue in
                persistViewMode(newValue)
            }
            .onChange(of: isPreviewDetached) { _, isDetached in
                // The setting is shared by every window. One showing only
                // its preview has that preview move out like the rest, and
                // shows the source in its place.
                if isDetached, selectedView == .preview {
                    selectedView = .both
                }
            }
            .onChange(of: showHelpAutomatically) { _, isOn in
                // However it was switched (toolbar, menu, Settings, another
                // device): off takes down the popover help has up rather than
                // leaving it until the caret next moves, and on brings up help
                // for where the caret is.
                if isOn {
                    guard selectedFile?.isTextEditable == true, selectedView != .preview else { return }
                    requestLanguageIntelligence(allowAutomaticCompletion: false)
                } else if !isManualLanguageHelpPresented {
                    signatureHelp = nil
                    hoverInfo = nil
                }
            }
            .onChange(of: syncScrolling) { _, isOn in
                guard isOn else { return }
                // Linked from where the code is, once both views have the
                // link: they get it in the update this change sets off.
                DispatchQueue.main.async {
                    scrollSync.alignPreviewToEditor()
                }
            }
            .onChange(of: isLogPresented) { _, isPresented in
                // Closing the log is the user having read its notices.
                if !isPresented {
                    noticeEntries.removeAll()
                    // So the same failure opens the log again next time.
                    presentedNoticeKeys.removeAll()
                }
            }
            .onChange(of: spellCheckingIgnoresCommands) { _, _ in
                Task {
                    await refreshLanguageServiceAnnotations()
                }
            }
            .onChange(of: lspDebugLoggingEnabled) { _, _ in
                syncLanguageServiceDebugLogging()
            }
            #if os(macOS)
            // Switched on in the Settings window, which belongs to no
            // document: each open document asks for the folder its PDF goes
            // to, if it has no grant for it yet. A grant made for another
            // document first is checked for again before asking, so a
            // folder is asked for once. The setting isn't synced between
            // devices, so only that switch sets this off.
            .onChange(of: autoExportPDFOnClose) { _, isOn in
                if isOn {
                    requestExportOnCloseFolderAccessIfNeeded(userInitiated: true)
                }
            }
            #endif
            .onDisappear {
                flushPendingEditorState()
                flushPendingScrollFraction()
                flushPendingPreviewViewport()
                #if os(iOS) || os(visionOS)
                cancelIOSDistractionFreeHide()
                #endif
                ScreenshotMode.noteClosed()
                setAutoPreviewEnabled(false)
                // Flush any pending folder writes before the view goes away.
                syncDirectoryToDisk()
                #if os(macOS)
                stopDirectoryWatcher()
                #endif
                // The export on close writes the same file, from the final text.
                cancelLivePDFExport()
                exportPDFOnCloseIfNeeded()
            }
            // Quitting doesn't make the view disappear, and the document
            // system saves only the opened file: folder writes still waiting
            // out their debounce would never land.
            #if os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                syncDirectoryToDisk()
            }
            #else
            // iOS gives no termination notice worth relying on; leaving the
            // foreground is the last dependable moment.
            .onChange(of: scenePhase) { _, phase in
                guard phase != .active else { return }
                syncDirectoryToDisk()
            }
            #endif
            // A package was replaced, reverted or deleted in Settings: what
            // is on screen was compiled against the old one.
            .onReceive(NotificationCenter.default.publisher(for: .typstPackagesDidChange)) { _ in
                syncLanguageServiceWorkspace()
                refreshPreview()
            }
            #if os(macOS)
            .touchBar {
                Button(action: exportPDF) {
                    Label("Export PDF", systemImage: "square.and.arrow.up")
                }
                Button(action: toggleParagraphComment) {
                    Label("Comment", systemImage: "text.badge.minus")
                }
                Button { formatSource(selectionOnly: false) } label: {
                    Label("Format", systemImage: "text.alignleft")
                }
                Button(action: showFindReplace) {
                    Label("Find", systemImage: "magnifyingglass")
                }
            }
            .background(DocumentProxyConfigurator(
                fileURL: fileURL,
                isDistractionFree: isDistractionFreeWindowChrome
            ))
            #endif
            .alert(
                "“\(pendingConflict?.fileName ?? "")” was changed on disk",
                isPresented: Binding(
                    get: { pendingConflict != nil },
                    set: { presented in
                        // Dismissed without choosing (Escape / window close):
                        // default to keeping the user's edits rather than leaving
                        // a divergence that a later reload would silently discard.
                        // A button dismisses the alert too, and whether its
                        // action or this setter runs first is SwiftUI's
                        // business. So wait a turn, then act only if no button
                        // answered: otherwise "Revert to Disk" could arrive to
                        // find its conflict already resolved the other way.
                        if !presented, let conflict = pendingConflict {
                            Task { @MainActor in
                                guard answeredConflictID != conflict.id else { return }
                                resolveConflictKeepingMine(conflict)
                            }
                        }
                    }
                ),
                presenting: pendingConflict
            ) { conflict in
                Button("Keep My Version") {
                    answeredConflictID = conflict.id
                    resolveConflictKeepingMine(conflict)
                }
                Button("Revert to Disk", role: .destructive) {
                    answeredConflictID = conflict.id
                    resolveConflictRevertingToDisk(conflict)
                }
            } message: { _ in
                Text("This file has unsaved changes here and was also modified by another program. Keep your version, or replace it with the version on disk?")
            }
    }

    @ViewBuilder
    private var detailCore: some View {
        #if os(macOS)
        workspacePanes
        #else
        workspacePanes
        #endif
    }

    private var workspacePanes: some View {
        ZStack(alignment: .trailing) {
            contentPane

            DiagnosticLogSlideOver(
                entries: syncEntries + noticeEntries + logEntries,
                isPresented: isLogPresented,
                onSelectDiagnostic: { seekToDiagnostic($0) }
            )
        }
    }

    @ViewBuilder
    private var contentPane: some View {
        #if os(macOS)
        contentView
            .ignoresSafeArea(.container, edges: macOSPaneBleedEdges(.top))
        #else
        contentView
        #endif
    }

    @ToolbarContentBuilder
    private var workspaceToolbarContent: some ToolbarContent {
        #if os(iOS) || os(visionOS)
        ToolbarItem(placement: .principal) {
            documentToolbarTitle
        }
        // The view controls live alongside the document actions on the right.
        // In compact width they collapse to a single full-screen preview button.
        ToolbarItemGroup(placement: .primaryAction) {
            if isCompactWidth {
                compactPreviewToggle
            } else {
                sourceVisibilityToggle
                scrollSyncToggle
                previewVisibilityToggle
                automaticHelpToggle
            }
            drawSymbolButton
        }
        #if os(iOS)
        // iPhone has room for two: the rest go in the overflow menu.
        .visibilityPriority(.high)
        #endif
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                setFileSidebarPresented(!isFileSidebarPresented)
            } label: {
                Label("Files", systemImage: "sidebar.trailing")
            }
            exportToolbarButton
            settingsToolbarButton
            logsToolbarButton
        }
        #else
        // The whole window toolbar is shown/hidden by value in the detail
        // (`.toolbar(_:for: .windowToolbar)`), so these items stay unconditional —
        // no per-item structural toggling that would perturb the editor.
        ToolbarItem(placement: .navigation) {
            macOSSidebarToggle
        }
        ToolbarItemGroup(placement: .primaryAction) {
            sourceVisibilityToggle
            scrollSyncToggle
            previewVisibilityToggle
            automaticHelpToggle
            drawSymbolButton
            exportToolbarButton
            logsToolbarButton
        }
        #endif
    }

    #if os(macOS)
    // True while the distraction-free chrome is auto-hidden. The toolbar stays
    // present (its title is removed via `.toolbar(removing: .title)`), but its
    // items are dropped so nothing — ghosts or an overflow chevron — lingers.
    private var macOSChromeHidden: Bool {
        // The popover hangs from a toolbar button, and would go with it.
        isDistractionFreeWindowChrome && distractionFreeChromeHidden && !isDrawSymbolPresented
    }

    // Our own sidebar toggle, replacing the default one removed from the sidebar
    // column. Because it's a regular toolbar item it rides with the rest of the
    // chrome — present whenever the toolbar is shown, gone when it auto-hides.
    private var macOSSidebarToggle: some View {
        Button {
            withAccessibleAnimation {
                columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
            }
        } label: {
            Label("Toggle Sidebar", systemImage: "sidebar.left")
        }
        .help("Toggle Sidebar")
    }

    // Shown under the document title, but only when editing a file other than the
    // package's compile target (the "main" file the sidebar marks). Empty when
    // editing the main file, so the title bar stays clean for the common case.
    private var documentSubtitle: String {
        guard !selectedPath.isEmpty,
              selectedPath != document.package.compileTargetPath else { return "" }
        return selectedPath
    }
    #endif

    // A pair of toolbar toggles controlling which panes are visible. They
    // drive `selectedView`; the bindings refuse to hide the last visible pane,
    // so something is always shown.
    private var sourceVisibleBinding: Binding<Bool> {
        Binding {
            selectedView != .preview
        } set: { wantVisible in
            if wantVisible {
                if selectedView == .preview { selectedView = .both }
            } else if selectedView == .both, !isPreviewDetached {
                // Hiding code from the split leaves the preview alone.
                selectedView = .preview
            }
        }
    }

    private var previewVisibleBinding: Binding<Bool> {
        Binding {
            selectedView != .source
        } set: { wantVisible in
            if wantVisible {
                if selectedView == .source {
                    selectedView = .both
                    refreshPreview()
                }
            } else if selectedView == .both {
                selectedView = .source
            }
        }
    }

    private var sourceVisibilityToggle: some View {
        Toggle(isOn: sourceVisibleBinding) {
            Label("Show Code", systemImage: "chevron.left.forwardslash.chevron.right")
        }
        .toggleStyle(.button)
        .labelStyle(.iconOnly)
        .help("Show Code")
        // With the preview in a window of its own, the code is all this
        // window has to show.
        .disabled(isPreviewDetached)
    }

    private var previewVisibilityToggle: some View {
        Toggle(isOn: previewVisibleBinding) {
            Label("Show Preview", systemImage: "doc.richtext")
        }
        .toggleStyle(.button)
        .labelStyle(.iconOnly)
        .help("Show Preview")
    }

    // The link between the two panes, and so between their two toggles:
    // while it is on, scrolling either one scrolls the other.
    private var scrollSyncToggle: some View {
        Toggle(isOn: $syncScrolling) {
            Label("Scroll Code and Preview Together", systemImage: "link")
        }
        .toggleStyle(.button)
        .labelStyle(.iconOnly)
        .help("Scroll Code and Preview Together")
        // There is nothing to keep together while only one of them shows.
        .disabled(selectedView != .both)
    }

    /// What the editor needs to scroll with the preview, while that is on.
    private var editorScrollSync: EditorScrollSync? {
        guard syncScrolling else { return nil }
        return EditorScrollSync(
            link: scrollSync,
            path: selectedPath,
            spansDocument: selectedPath == document.package.compileTargetPath
        )
    }

    // Compact width can't fit both panes, so a single button flips between the
    // editor and a full-screen preview.
    private var compactPreviewBinding: Binding<Bool> {
        Binding {
            selectedView == .preview
        } set: { showPreview in
            if showPreview {
                selectedView = .preview
                refreshPreview()
            } else {
                selectedView = .source
            }
        }
    }

    /// Function help and documentation that pop up on their own as the caret
    /// moves through code. Escape sends away one popover; this keeps them all
    /// away until it is switched back on. The same setting as in Settings.
    private var automaticHelpToggle: some View {
        Toggle(isOn: $showHelpAutomatically) {
            Label("Show Function Help Automatically", systemImage: "text.bubble")
        }
        .toggleStyle(.button)
        .labelStyle(.iconOnly)
        .help(showHelpAutomatically ? "Stop Showing Function Help Automatically" : "Show Function Help Automatically")
    }

    private var compactPreviewToggle: some View {
        Toggle(isOn: compactPreviewBinding) {
            Label("Show Preview", systemImage: "doc.richtext")
        }
        .toggleStyle(.button)
        .labelStyle(.iconOnly)
        .help("Show Preview")
    }

    /// Finds a symbol's name from a sketch of it.
    private var drawSymbolButton: some View {
        Button {
            #if os(iOS)
            // The popover covers this button, yet still counts as presented
            // for a second after a tap outside has closed it.
            if isDrawSymbolPresented {
                reopensDrawSymbol = true
                return
            }
            #endif
            toggleDrawSymbol()
        } label: {
            Label("Draw Symbol", systemImage: "scribble")
        }
        .help("Draw Symbol")
        .disabled(selectedFile?.isTextEditable != true)
        .popover(isPresented: $isDrawSymbolPresented, arrowEdge: .bottom) {
            DrawSymbolView(selection: drawSymbolSelection, context: drawSymbolContext, onInsert: insertDrawing)
        }
        #if os(iOS)
        .onChange(of: sourceText) { old, new in
            // An equation dragged out of the popover can land before it.
            guard isDrawSymbolPresented, let moved = drawSymbolSelection?.following(old, to: new) else { return }
            drawSymbolSelection = moved
        }
        .onChange(of: isDrawSymbolPresented) { _, isPresented in
            guard !isPresented, reopensDrawSymbol else { return }
            reopensDrawSymbol = false
            // Not in this update, which has yet to see it closed.
            Task { presentDrawSymbol() }
        }
        #endif
    }

    private func toggleDrawSymbol() {
        #if os(iOS)
        if isCompactWidth {
            if !isSketchKeyboardPresented { showSourceForInsertion() }
            isSketchKeyboardPresented.toggle()
            return
        }
        #endif
        if isDrawSymbolPresented {
            isDrawSymbolPresented = false
        } else {
            presentDrawSymbol()
        }
    }

    /// Opens Draw Symbol on what is selected now, whatever becomes of the
    /// selection while it is open.
    private func presentDrawSymbol() {
        drawSymbolSelection = nil
        drawSymbolContext = EquationContext()
        if DrawSymbolView.readsEquations, let selectedFile, selectedFile.isTypstSource {
            let selection = MathExpression(in: sourceText, selection: currentEditorRange)
            drawSymbolSelection = selection
            drawSymbolContext = EquationContext(
                preamble: selection?.preamble ?? MathExpression.preamble(in: sourceText, at: currentEditorRange.location),
                package: document.package, path: selectedFile.path
            )
        }
        isDrawSymbolPresented = true
    }

    #if os(iOS)
    private var sketchKeyboard: SketchKeyboard? {
        guard isCompactWidth, isSketchKeyboardPresented else { return nil }
        return SketchKeyboard(
            onInsert: { insertDrawing(.symbol($0)) },
            onDismiss: { isSketchKeyboardPresented = false }
        )
    }
    #endif

    private var exportToolbarButton: some View {
        // iOS presents the system share sheet, macOS a save panel — label each honestly.
        #if os(iOS) || os(visionOS)
        let exportTitle = "Share"
        #else
        let exportTitle = "Export PDF"
        #endif
        return Button(action: exportPDF) {
            Label(exportTitle, systemImage: "square.and.arrow.up")
        }
        .disabled(!supportsPDFExport)
        .help(exportTitle)
    }

    private var settingsToolbarButton: some View {
        Button {
            presentSettings()
        } label: {
            Label("Settings", systemImage: "gearshape")
        }
        .help("Settings")
        .popoverTip(isUntouchedSampleDocument ? sampleContentTip : nil, action: handleSampleContentTipAction)
    }

    private func handleSampleContentTipAction(_ action: Tips.Action) {
        guard action.id == SampleContentTip.openSettingsActionID else { return }
        sampleContentTip.invalidate(reason: .actionPerformed)
        presentSettings()
    }

    /// The Settings window on the Mac, which stays open beside the
    /// documents; a sheet over this document on iPad and iPhone.
    private func presentSettings() {
        #if os(macOS)
        openSettings()
        #else
        isSettingsPresented = true
        #endif
    }

    private var sampleContentTip: SampleContentTip { SampleContentTip() }

    /// Whether the document is still exactly the sample a new document starts
    /// with (see `SampleContentTip`).
    private var isUntouchedSampleDocument: Bool {
        document.package.files.count == 1
            && document.package.files.first?.data == Self.sampleDocumentData
    }

    private static let sampleDocumentData = DocumentPackage.defaultFiles().first?.data

    private var autoPreviewBinding: Binding<Bool> {
        Binding {
            isAutoPreviewEnabled
        } set: { enabled in
            setAutoPreviewEnabled(enabled)
        }
    }

    private var autoPreviewToggle: some View {
        Toggle(isOn: autoPreviewBinding) {
            Label("Auto", systemImage: "arrow.triangle.2.circlepath")
        }
        .toggleStyle(.button)
        .help(isAutoPreviewEnabled ? "Disable Auto Preview" : "Enable Auto Preview")
        .accessibilityLabel(isAutoPreviewEnabled ? "Disable Auto Preview" : "Enable Auto Preview")
    }

    private var logsToolbarButton: some View {
        Button(action: performStatusToolbarAction) {
            ToolbarStatusIcon(
                isLogPresented: isLogPresented,
                isCompiling: isPreviewCompiling,
                hasErrorLogs: hasErrorLogs
            )
        }
        .help(statusToolbarHelp)
        .accessibilityLabel(statusToolbarAccessibilityLabel)
    }

    private var statusToolbarHelp: String {
        if isLogPresented { return "Hide Logs" }
        if isPreviewCompiling { return "Stop Compiling" }
        if hasErrorLogs { return "Show Logs" }
        return "Compile Clean"
    }

    private var statusToolbarAccessibilityLabel: String {
        statusToolbarHelp
    }

    private func performStatusToolbarAction() {
        if isLogPresented {
            dismissLogs()
        } else if isPreviewCompiling {
            // Compiling state shows the stop icon — tapping cancels the compile.
            stopPreviewCompile()
        } else if hasErrorLogs {
            presentLogs()
        } else {
            // Clean state shows the run icon — tapping recompiles the preview.
            refreshPreview()
        }
    }

    #if os(iOS) || os(visionOS)
    private var documentToolbarFilename: String {
        guard let fileURL else { return "Typeset" }
        if fileURL.pathExtension.lowercased() == "typeset" {
            return fileURL.deletingPathExtension().lastPathComponent
        }
        return fileURL.lastPathComponent
    }

    private var documentEditedTitle: String {
        if selectedPath.isEmpty {
            documentToolbarFilename
        } else {
            "\(documentToolbarFilename) - \(selectedPath)"
        }
    }

    // The document breadcrumb shown as the toolbar's principal item. macOS uses
    // the standard system document title (name + proxy + "Edited") instead.
    private var documentToolbarTitle: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                Text(documentToolbarFilename)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if !selectedPath.isEmpty {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)

                    Text(selectedPath)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .fixedSize(horizontal: true, vertical: false)

            // iPhone hasn't room for both beside the buttons.
            if isCompactWidth {
                Text(compactToolbarTitle)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .minimumScaleFactor(0.75)
            }
        }
        // A wider title on iPhone would push Draw Symbol into the overflow menu.
        .frame(maxWidth: isCompactWidth ? 120 : 520)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(toolbarAccessibilityTitle)
    }

    /// The document's name, or that of a file in it other than the main one.
    private var compactToolbarTitle: String {
        guard !selectedPath.isEmpty, selectedPath != document.package.compileTargetPath else {
            return documentToolbarFilename
        }
        return (selectedPath as NSString).lastPathComponent
    }

    private var toolbarAccessibilityTitle: String {
        documentEditedTitle
    }
    #endif

    #if os(iOS) || os(visionOS)
    private var shouldHideIOSDistractionFreeChrome: Bool {
        // Until the chrome has been measured there's no band to reveal it
        // from, so it stays up.
        isDistractionFreeWindowChrome && hasSeenIOSDistractionFreePointer && !isIOSDistractionFreePointerInRevealArea
            && iosChromeBottomEdge > 0
            // The popover hangs from a toolbar button, and would go with it.
            && !isDrawSymbolPresented
    }

    private var iosToolbarVisibility: Visibility {
        shouldHideIOSDistractionFreeChrome ? .hidden : .visible
    }

    // Pointer positions are in window coordinates. The reveal band is the strip
    // the chrome occupies when it's showing; the hide threshold is one chrome
    // extent further down, the hysteresis that keeps the bar steady while the
    // pointer lingers just below it.
    private var iosDistractionFreeRevealEdge: CGFloat {
        iosChromeBottomEdge
    }

    private var iosDistractionFreeHideEdge: CGFloat {
        iosChromeBottomEdge * 2
    }

    @ViewBuilder
    private var iosDistractionFreeRevealTouchTarget: some View {
        if shouldHideIOSDistractionFreeChrome {
            Color.clear
                .contentShape(Rectangle())
                .frame(height: iosDistractionFreeRevealEdge)
                .ignoresSafeArea(.container, edges: .top)
                .onTapGesture {
                    revealIOSDistractionFreeChrome()
                }
                .onContinuousHover(coordinateSpace: .global) { phase in
                    handleIOSDistractionFreeHover(phase)
                }
        }
    }

    private func handleIOSDistractionFreeHover(_ phase: HoverPhase) {
        guard isDistractionFreeWindowChrome else { return }
        switch phase {
        case .active(let location):
            hasSeenIOSDistractionFreePointer = true
            iosDistractionFreeLastHoverY = location.y
            if location.y <= iosDistractionFreeRevealEdge {
                cancelIOSDistractionFreeHide()
                setIOSDistractionFreeChromeRevealed(true)
            } else if location.y >= iosDistractionFreeHideEdge {
                scheduleIOSDistractionFreeHide()
            }
        case .ended:
            // Moving across toolbar buttons can emit transient `.ended` phases
            // even though the pointer is still in the chrome reveal region.
            // Only hide after we have actually seen the pointer below the
            // hysteresis band; otherwise leave the toolbar stable.
            if let iosDistractionFreeLastHoverY,
               iosDistractionFreeLastHoverY >= iosDistractionFreeHideEdge {
                scheduleIOSDistractionFreeHide()
            }
        }
    }

    private func revealIOSDistractionFreeChrome() {
        hasSeenIOSDistractionFreePointer = true
        iosDistractionFreeLastHoverY = 0
        cancelIOSDistractionFreeHide()
        setIOSDistractionFreeChromeRevealed(true)
    }

    private func handleIOSDistractionFreePreferenceChange(_ enabled: Bool) {
        guard !enabled else { return }
        cancelIOSDistractionFreeHide()
        hasSeenIOSDistractionFreePointer = false
        iosDistractionFreeLastHoverY = nil
        setIOSDistractionFreeChromeRevealed(false)
    }

    private func setIOSDistractionFreeChromeRevealed(_ isRevealed: Bool) {
        guard isIOSDistractionFreePointerInRevealArea != isRevealed else { return }
        isIOSDistractionFreePointerInRevealArea = isRevealed
    }

    private func scheduleIOSDistractionFreeHide() {
        guard isIOSDistractionFreePointerInRevealArea else { return }
        cancelIOSDistractionFreeHide()
        iosDistractionFreeHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.iosDistractionFreeHideDelay)
            guard !Task.isCancelled else { return }
            setIOSDistractionFreeChromeRevealed(false)
        }
    }

    private func cancelIOSDistractionFreeHide() {
        iosDistractionFreeHideTask?.cancel()
        iosDistractionFreeHideTask = nil
    }
    #endif

    private func fileSidebar(dismissAfterSelect: Bool) -> FileSidebar {
        FileSidebar(
            files: document.package.files,
            folders: document.package.allFolderPaths,
            selectedPath: selectedPath,
            selectedFolderPath: selectedFolderPath,
            packageFilePaths: Set(document.package.files.map(\.path)),
            packageFolderPaths: Set(document.package.allFolderPaths),
            compileTargetPath: document.package.compileTargetPath,
            canSetCompileTarget: canSetCompileTarget,
            expandedFolders: Set(document.package.state.expandedFolders),
            documentSymbols: documentSymbols,
            restoredSidebarTabRawValue: ScreenshotMode.sidebarTab ?? document.package.state.sidebarTab,
            findActivation: $isFindActivationPending,
            referenceFilterActivation: $pendingReferenceFilter,
            pendingEdit: $pendingFileTreeEdit,
            onSidebarTabChange: persistSidebarTab,
            onSelectSymbolRange: selectSymbolRange,
            onSearchSelectMatch: { jumpToSearchMatch(path: $0, range: $1) },
            onSearchReplaceMatch: { replaceSearchMatch(path: $0, range: $1, replacement: $2, configuration: $3) },
            onSearchReplaceAll: { replaceAllSearchMatches(replacement: $0, configuration: $1) },
            onNewFile: prepareNewFile,
            onNewFolder: prepareNewFolder,
            onImportFromPicker: { isImporterPresented = true },
            onSelectFile: { path in
                select(path)
                if dismissAfterSelect {
                    isFileSidebarPresented = false
                }
            },
            onSelectFolder: { selectedFolderPath = $0 },
            onExpandedFoldersChange: updateExpandedFolders,
            onMoveFile: moveFile,
            onMoveFolder: moveFolder,
            onImportFiles: importExternalFiles,
            onImportPhotos: importPhotos,
            onRenameFile: renameFile,
            onRenameFolder: renameFolder,
            onDeleteFile: deleteFile,
            onDuplicateFile: duplicateFile,
            onDeleteFolder: deleteFolder,
            onSetCompileTarget: setCompileTarget,
            onError: { title, message in
                // The sidebar composes its own titles as plain strings.
                recordLog("\(title)", message: message, level: .error, present: true)
            }
        )
    }

    private var commandSet: TypesetCommandSet {
        TypesetCommandSet(
            showSource: { selectedView = .source },
            showSourceAndPreview: {
                selectedView = .both
                refreshPreview()
            },
            showPreview: {
                if isPreviewDetached {
                    // There is no hiding the code here, so the preview is
                    // "shown" by bringing its window forward.
                    selectedView = .both
                    #if os(macOS)
                    detachedPreviewFocusRequest += 1
                    #endif
                } else {
                    selectedView = .preview
                }
                refreshPreview()
            },
            setPreviewInSeparateWindow: setPreviewInSeparateWindow,
            exportPDF: exportPDF,
            exportPDFToDefaultLocation: exportPDFToDefaultLocation,
            canExportPDFToDefaultLocation: canExportPDFToDefaultLocation,
            printDocument: printDocument,
            sharePDF: {
                #if os(macOS)
                sharePDF()
                #else
                exportPDF()
                #endif
            },
            newFolder: prepareNewFolder,
            toggleLogs: {
                withAccessibleAnimation(.snappy(duration: 0.28)) {
                    isLogPresented.toggle()
                }
            },
            requestCompletion: { requestLanguageIntelligence(forceCompletion: true) },
            showFindReplace: showFindReplace,
            useSelectionForFind: useSelectionForFind,
            showFindInFiles: showFindInFiles,
            findNext: { selectFindMatch(direction: .next) },
            findPrevious: { selectFindMatch(direction: .previous) },
            replaceCurrentMatch: replaceCurrentFindMatch,
            toggleParagraphComment: toggleParagraphComment,
            expandSelection: { expandSelection() },
            shrinkSelection: shrinkSelection,
            canShrinkSelection: !selectionExpansionHistory.isEmpty,
            goToDefinition: { goToDefinition() },
            findReferences: { findReferences() },
            renameSymbol: { beginSymbolRename() },
            goToNextIssue: { goToIssue(.next) },
            goToPreviousIssue: { goToIssue(.previous) },
            hasIssues: hasIssues,
            showCodeActions: { showCodeActions() },
            formatDocument: { formatSource(selectionOnly: false) },
            formatSelection: { formatSource(selectionOnly: true) },
            insertFigure: insertFigure,
            insertTable: insertTable,
            insertPythonScript: insertPythonScript,
            drawSymbol: toggleDrawSymbol,
            showLineNumbers: showLineNumbers,
            setShowLineNumbers: { showLineNumbers = $0 },
            showSettings: { presentSettings() },
            documentURL: fileURL
        )
    }

    #if os(macOS)
    private var navigationColumnVisibility: Binding<NavigationSplitViewVisibility> {
        Binding {
            columnVisibility
        } set: { visibility in
            columnVisibility = visibility
            if let isVisible = sidebarVisibilityState(for: visibility) {
                updateSidebarVisibility(isVisible)
            }
        }
    }

    private func sidebarVisibilityState(for visibility: NavigationSplitViewVisibility) -> Bool? {
        switch visibility {
        case .detailOnly:
            return false
        case .all, .doubleColumn:
            return true
        case .automatic:
            return nil
        default:
            return nil
        }
    }
    #endif

    #if os(iOS) || os(visionOS)
    /// Moves the file sidebar between column and sheet when the width class
    /// changes, as when an iPhone folds or unfolds. Swapping one for the other
    /// while the window is still resizing is a race: the retired one reports
    /// its dismissal late and the new one can fail to come up, either of
    /// which leaves the sidebar closed. So the old one comes down first, the
    /// change settles, and only then does the new one go up.
    private func fileSidebarHandoff() async {
        if isFileSidebarSettled {
            isFileSidebarSettled = false
            fileSidebarInspectorPresented = false
            fileSidebarSheetPresented = false
            try? await Task.sleep(for: .milliseconds(700))
            // A newer change restarted the handoff.
            guard !Task.isCancelled else { return }
        }
        isFileSidebarSettled = true
        syncFileSidebarPresentation()
    }

    private func syncFileSidebarPresentation() {
        guard isFileSidebarSettled else { return }
        let isShown = isFileSidebarPresented
        if fileSidebarInspectorPresented != (isShown && !usesFileSidebarSheet) {
            fileSidebarInspectorPresented = isShown && !usesFileSidebarSheet
        }
        if fileSidebarSheetPresented != (isShown && usesFileSidebarSheet) {
            fileSidebarSheetPresented = isShown && usesFileSidebarSheet
        }
    }

    /// Whether the file sidebar goes up as a sheet rather than an inspector
    /// column. visionOS has no inspector, so there it is a sheet at any width.
    private var usesFileSidebarSheet: Bool {
        #if os(visionOS)
        true
        #else
        isCompactWidth
        #endif
    }

    /// The inspector's content. The column bounds only apply in regular width:
    /// iOS has no small-control fallback for the tab picker, and the Files
    /// toolbar's four touch-size buttons need about 224pt, so the column stops
    /// short of the macOS sidebar's 140pt minimum. The detents only apply to
    /// the compact sheet.
    private var iosFileSidebarInspector: some View {
        fileSidebar(dismissAfterSelect: false)
            #if !os(visionOS)
            .inspectorColumnWidth(min: 240, ideal: 320, max: 480)
            #endif
            .presentationDetents([.medium, .large])
            // Attached here rather than on the workspace: in compact width the
            // inspector is a sheet, and a view underneath an active sheet can't
            // present another one.
            .fileImporter(
                isPresented: $isImporterPresented,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true,
                onCompletion: handleImporterResult
            )
    }
    #endif

    private func handleImporterResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            importExternalFiles(urls, toFolder: folderCreationParent, copyOriginals: true)
        case .failure(let error):
            recordLog("Import failed", message: error.localizedDescription, level: .error, present: true)
        }
    }

    @ViewBuilder
    private var contentView: some View {
        switch resolvedView {
        case .source:
            sourcePane
        case .preview:
            preview
        case .both:
            adaptiveSplitView
        }
    }

    /// What this window shows of `selectedView`.
    ///
    /// In compact width (iPhone, narrow multitasking windows) there isn't room
    /// for a side-by-side split, so the "both" mode collapses to the editor.
    /// The preview is reached full-screen via the single preview toolbar button.
    /// With the preview in a window of its own, this one keeps the editor.
    private var resolvedView: WorkspaceViewMode {
        if isPreviewDetached {
            return .source
        }
        if isCompactWidth, selectedView == .both {
            return .source
        }
        return selectedView
    }

    /// Whether the preview has a window to itself instead of a pane of this
    /// one. While it does, `selectedView` is never `.preview`: the editor is
    /// all this window has, so `.both` means the preview's window is open
    /// and `.source` that it is closed.
    private var isPreviewDetached: Bool {
        #if os(macOS)
        previewInSeparateWindow
        #else
        false
        #endif
    }

    /// Turns the mode on or off from this window (the View menu). The
    /// setting is every window's, but having asked for it here, this
    /// document's preview comes up in its window even if it was hidden.
    /// Settings, a window of no document's, only switches the setting.
    private func setPreviewInSeparateWindow(_ isOn: Bool) {
        guard previewInSeparateWindow != isOn else { return }
        previewInSeparateWindow = isOn
        if isOn, selectedView != .both {
            selectedView = .both
            refreshPreview()
        }
    }

    private var isCompactWidth: Bool {
        #if os(iOS) || os(visionOS)
        return horizontalSizeClass == .compact
        #else
        return false
        #endif
    }

    private func dismissLogs() {
        withAccessibleAnimation(.snappy(duration: 0.28)) {
            isLogPresented = false
        }
    }

    private func presentLogs() {
        withAccessibleAnimation(.snappy(duration: 0.28)) {
            isLogPresented = true
        }
    }

    private var adaptiveSplitView: some View {
        GeometryReader { proxy in
            let orientation = splitOrientation(for: proxy.size)

            Group {
                switch orientation {
                case .horizontal:
                    horizontalSplitView
                case .vertical:
                    verticalSplitView
                }
            }
            .accessibleAnimation(.snappy(duration: 0.24), value: orientation)
        }
    }

    @ViewBuilder
    private var horizontalSplitView: some View {
        #if os(macOS)
        HSplitView {
            sourcePane
                .frame(minWidth: 280, idealWidth: 460, maxWidth: .infinity)
            preview
                .frame(minWidth: 320)
        }
        #else
        PaneSplit(fraction: $paneSplitFraction) {
            sourcePane
        } trailing: {
            preview
        }
        #endif
    }

    @ViewBuilder
    private var verticalSplitView: some View {
        #if os(macOS)
        VSplitView {
            sourcePane
                .frame(minHeight: 220, idealHeight: 360, maxHeight: .infinity)
            preview
                .frame(minHeight: 240)
        }
        #else
        VStack(spacing: 0) {
            sourcePane
            Divider()
            preview
        }
        #endif
    }

    @ViewBuilder
    private var sourcePane: some View {
        StableSourcePane {
            selectedFileView
        }
        // An overlay, not a ZStack sibling, so the panel can't size the pane
        // and push the editor aside when the pane is narrower than it.
        .overlay(alignment: .topTrailing) {
            if isFindReplacePresented, selectedFile?.isTextEditable == true {
                FindReplacePanel(
                    findText: $findText,
                    replaceText: $replaceText,
                    isCaseSensitive: $findIsCaseSensitive,
                    isWholeWord: $findIsWholeWord,
                    usesRegularExpression: $findUsesRegularExpression,
                    currentIndex: currentFindMatchDisplayIndex,
                    matchCount: findMatchRanges.count,
                    errorMessage: findPatternError,
                    focusRequest: findFocusRequest,
                    onFindChanged: selectFirstFindMatch,
                    onPrevious: { selectFindMatch(direction: .previous) },
                    onNext: { selectFindMatch(direction: .next) },
                    onReplace: replaceCurrentFindMatch,
                    onReplaceAll: replaceAllFindMatches,
                    onClose: { isFindReplacePresented = false }
                )
                .padding(.top, findPanelTopInset + 6)
                .padding(.horizontal, 14)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .accessibleAnimation(.snappy(duration: 0.18), value: isFindReplacePresented)
        #if os(macOS)
        // The Mac's Settings live in the app menu, so there is no toolbar
        // button for the tip to point at (as it does on iOS). It sits at the
        // foot of the source pane: over the preview's white page its glass
        // and light text can't be read.
        .overlay(alignment: .bottom) {
            if isUntouchedSampleDocument {
                TipView(sampleContentTip, action: handleSampleContentTipAction)
                    .frame(maxWidth: 360)
                    .padding(16)
            }
        }
        #endif
        // Carry the top-edge extension directly (like the preview does), so
        // StableSourcePane's clip reaches into the title-bar region in
        // distraction-free mode instead of cutting the editor there and leaving
        // the surface behind it showing as an opaque strip. Outside
        // distraction-free the Mac's pane starts below the toolbar.
        #if os(macOS)
        .ignoresSafeArea(.container, edges: macOSPaneBleedEdges(.top))
        #else
        .ignoresSafeArea(.container, edges: .top)
        #endif
    }

    @ViewBuilder
    private var selectedFileView: some View {
        if let selectedFile {
            if selectedFile.isTextEditable {
                SourceEditor(
                    text: sourceTextBinding(forEditorAt: selectedPath),
                    selectedRange: $selectedRange,
                    isEditable: true,
                    focusRequest: sourceEditorFocusRequest,
                    commentToggleRequest: commentToggleRequest,
                    snippetInsertion: snippetInsertion,
                    textReplacement: textReplacement,
                    handledRequests: handledEditorRequests,
                    insertableImagePaths: insertableImagePaths,
                    insertableTypstPaths: insertableTypstPaths,
                    imageInsertTemplate: imageInsertTemplate,
                    onImportExternalFile: importExternalFileForSourceDrop,
                    onImportPastedImage: importPastedImageForSourcePaste,
                    diagnostics: sourceDiagnostics[selectedPath] ?? [],
                    proseRanges: sourceProseRanges[selectedPath]?.source == sourceText
                        ? sourceProseRanges[selectedPath]?.ranges ?? []
                        : [],
                    proseRangesAreCurrent: sourceProseRanges[selectedPath]?.source == sourceText,
                    completions: completionItems,
                    hoverInfo: hoverInfo,
                    cursorDiagnostic: cursorLineDiagnostic,
                    signatureHelp: signatureHelp,
                    referenceLocations: referenceLocations,
                    codeActions: codeActions,
                    selectedCompletionIndex: selectedCompletionIndex,
                    showLineNumbers: showLineNumbers,
                    // Spell-checking (and the autocorrection that rides along
                    // with it) is prose tooling: it would rewrite words inside
                    // a data file or a generator script.
                    spellCheckingEnabled: spellCheckingEnabled && selectedFile.isTypstSource,
                    syntax: SourceSyntax.forPath(selectedFile.path),
                    onTextChange: { [editorPath = selectedPath] text, range in
                        updateSource(text, selectionRange: range, fromEditorAt: editorPath)
                    },
                    onSelectionChange: updateEditorSelection,
                    onCompletionSelected: insertCompletion,
                    onCompletionMove: moveCompletionSelection,
                    onCompletionAccept: acceptSelectedCompletion,
                    onCompletionDismiss: clearCompletions,
                    onHelpDismiss: dismissLanguageHelp,
                    onDiagnosticDismiss: dismissCursorDiagnostic,
                    onShowFunctionHelp: showFunctionHelp,
                    onShowSignatureHelp: showSignatureHelp,
                    onGoToDefinition: { goToDefinition(at: $0) },
                    onCommandClick: { handleCommandClick(at: $0) },
                    onRevealInPreview: { revealInPreview(path: selectedPath, location: $0) },
                    onFindReferences: { findReferences(at: $0) },
                    onRenameSymbol: { beginSymbolRename(at: $0) },
                    onShowCodeActions: { showCodeActions(at: $0) },
                    onReferenceSelected: selectReferenceLocation,
                    onReferencesDismiss: { referenceLocations = [] },
                    onCodeActionSelected: applyCodeAction,
                    onCodeActionsDismiss: { codeActions = [] },
                    onEditorInteraction: {
                        dismissManualLanguageHelp()
                        codeActions = []
                        issueNavigationLocation = nil
                    },
                    onScrollFractionChange: handleEditorScrollFraction,
                    scrollRestore: SourceEditorScrollRestore(
                        token: scrollRestoreToken,
                        fraction: scrollRestoreFraction,
                        selection: scrollRestoreSelection,
                        revealSelection: scrollRestoreReveal
                    ),
                    scrollSync: editorScrollSync
                )
                #if os(macOS)
                // In distraction-free the source pane ignores the top safe
                // area (so its surface reaches the top edge), which makes
                // SwiftUI disable the scroll view's automatic toolbar inset,
                // so the code would otherwise sit under the toolbar. Pin it to
                // the chrome height instead; below the standard toolbar, to 0.
                // iOS needs nothing here: its editor takes the corner-adapted
                // safe area, which clears the windowed-app controls even once
                // distraction-free hides the navigation bar.
                .environment(\.sourceEditorFixedTopInset, macOSEditorTopInset)
                #elseif os(iOS)
                .environment(\.sketchKeyboard, sketchKeyboard)
                #endif
                .id(selectedPath)
            } else {
                PackageAssetPreview(file: selectedFile)
            }
        } else {
            ContentUnavailableView("No File Selected", systemImage: "doc")
        }
    }

    /// Where the chrome ends, measured from the top of the source pane (the
    /// window's top edge, or on the Mac outside distraction-free the foot of
    /// the toolbar). The find panel sits below it in both modes, so it neither slips under a revealed toolbar nor moves as
    /// distraction-free hides it. On iOS that also keeps it below the reveal
    /// band, so reaching for the panel doesn't bring the bar back.
    private var findPanelTopInset: CGFloat {
        #if os(macOS)
        macOSEditorTopInset
        #else
        iosChromeBottomEdge
        #endif
    }

    private var preview: some View {
        previewView { range in
            seek(to: range)
        }
        #if os(macOS)
        .ignoresSafeArea(.container, edges: macOSPaneBleedEdges(.vertical))
        #else
        .ignoresSafeArea(.container, edges: .vertical)
        #endif
    }

    private func previewView(onSeek: @escaping (SourceRange) -> Void) -> PDFPreviewView {
        PDFPreviewView(
            preview: previewPDF,
            revision: previewRevision,
            renderWarmupDelay: previewRenderWarmupDelay,
            restoredViewport: restoredPreviewViewport,
            onViewportChange: handlePreviewViewportChange,
            revealRequest: previewRevealRequest,
            scrollSync: syncScrolling ? scrollSync : nil,
            onSeek: onSeek
        )
    }

    #if os(macOS)
    /// The preview as its own window shows it (`DetachedPreviewPresenter`).
    /// That window is no scene of SwiftUI's, so it publishes this document's
    /// commands the way the document window does: the menus go on acting on
    /// the document while the preview has the keyboard.
    private func detachedPreview(commands: TypesetCommandSet) -> some View {
        previewView { range in
            seek(to: range)
            // The caret has moved in the other window, and typing should
            // follow it there as it does from the pane.
            documentWindowFocusRequest += 1
        }
        .focusedSceneValue(\.typesetCommands, commands)
    }
    #endif

    private var selectedFile: PackageFile? {
        document.package.selectedFile
    }

    private var insertableImagePaths: Set<String> {
        Set(document.package.files.compactMap { file in
            Self.isImageFile(path: file.path) ? file.path : nil
        })
    }

    private var insertableTypstPaths: Set<String> {
        Set(document.package.files.compactMap { file in
            file.isTypstSource ? file.path : nil
        })
    }

    private var splitBehavior: SplitBehavior {
        SplitBehavior(rawValue: splitBehaviorRaw) ?? .sideBySide
    }

    private var themePreference: ThemePreference {
        ThemePreference(rawValue: themePreferenceRaw) ?? .system
    }

    private var windowChromePreference: WindowChromePreference {
        WindowChromePreference.stored(
            raw: windowChromeRaw,
            legacyDistractionFree: legacyDistractionFreeWindowChrome
        )
    }

    private var isDistractionFreeWindowChrome: Bool {
        windowChromePreference.usesDistractionFreeChrome
    }

    private var canSetCompileTarget: Bool {
        fileURL?.pathExtension.lowercased() != "typ"
    }

    private func splitOrientation(for size: CGSize) -> SplitOrientation {
        #if os(iOS) || os(visionOS)
        // iOS always shows code and preview side by side — never stacked. The
        // size class alone decides whether there's a split at all (see
        // `resolvedView`), and the panes divide the width left inside the
        // horizontal safe area, so a vertical bar or the inspector column
        // narrows them rather than covering them.
        return .horizontal
        #else
        switch splitBehavior {
        case .automatic:
            guard size.width > 0 else { return .horizontal }
            return (size.height / size.width) >= tallSplitThreshold ? .vertical : .horizontal
        case .sideBySide:
            return .horizontal
        case .stacked:
            return .vertical
        }
        #endif
    }

    private func loadTypstDirectoryIfNeeded() {
        guard let fileURL,
              fileURL.pathExtension.lowercased() == "typ",
              loadedTypstDirectoryFileURL != fileURL else {
            return
        }

        #if os(macOS)
        // The sandbox grant for a bare .typ document covers only the file
        // itself; reading and editing its siblings needs a folder grant.
        let directoryURL = fileURL.deletingLastPathComponent()
        guard FolderAccessStore.hasAccess(to: directoryURL, requiresWrite: true) else {
            // The open panel is modal; run it outside the view-update cycle.
            Task { @MainActor in
                guard FolderAccessStore.ensureAccess(
                    to: directoryURL,
                    requiresWrite: true,
                    message: "Typeset edits and previews every file in the folder that contains “\(fileURL.lastPathComponent)”. Grant access to “\(directoryURL.lastPathComponent)” to open it."
                ) else {
                    recordLog(
                        "Folder access needed",
                        message: "Typeset can't open \(directoryURL.path) without permission. Reopen the file to grant access to its folder.",
                        level: .error,
                        present: true
                    )
                    return
                }
                loadTypstDirectory(openedFileURL: fileURL)
                // The first compile ran before this grant, on the lone document
                // file, so it couldn't read the document's imports or assets.
                // Recompile now that the whole folder is accessible.
                refreshPreview()
            }
            return
        }
        #endif

        loadTypstDirectory(openedFileURL: fileURL)
    }

    private func loadTypstDirectory(openedFileURL fileURL: URL) {
        guard loadedTypstDirectoryFileURL != fileURL else { return }
        syncEntries = []
        syncEntryIDs = [:]
        activeCloudDownloads = []
        cloudDownloadAttempts = [:]

        do {
            let didAccess = fileURL.startAccessingSecurityScopedResource()
            defer {
                if didAccess {
                    fileURL.stopAccessingSecurityScopedResource()
                }
            }

            let loaded = try DocumentPackage(
                directoryURL: fileURL.deletingLastPathComponent(),
                openedFileURL: fileURL,
                openedFileIsAuthoritative: true
            )
            // Not an edit: undoing it would put back the lone-file package.
            withoutDocumentUndo {
                document.package = loaded
            }
            loadedTypstDirectoryFileURL = fileURL
            // The freshly loaded package already matches the folder on disk.
            resetDiskSnapshotFromPackage()
            #if os(macOS)
            startDirectoryWatcher()
            #endif
            selectedPath = ""
            selectedFolderPath = nil
            select(document.package.selectedPath, restoringEditorState: true)
            reportSkippedFiles(document.package.skippedFiles)
            startCloudDownloads(for: document.package)
        } catch {
            recordLog("Directory load failed", message: error.localizedDescription, level: .error, present: true)
        }
    }

    /// Surfaces the folder files the loader left out (a stale cloud entry
    /// whose content is gone, an unreadable file) as sticky warnings in the
    /// log. The document still opens; these files are simply not part of it,
    /// and the write-through never touches them.
    private func reportSkippedFiles(_ skipped: [SkippedFile]) {
        for file in skipped {
            setSyncEntry(
                for: file.path,
                title: "Left out: \(file.path)",
                message: "This file could not be read (\(file.reason)), so it is not part of the document. It was left untouched on disk.",
                level: .warning
            )
        }
    }

    /// Requests the files the loader found still living in the cloud and shows
    /// each one's progress in the log. On arrival the folder is re-read so the
    /// file joins the document and the preview recompiles. A file that fails
    /// stays reported and is requested again on each later re-read (subject
    /// to `cloudDownloadRetryInterval`), so a provider that recovers — or a
    /// file evicted after open — is picked up without reopening.
    private func startCloudDownloads(for package: DocumentPackage) {
        guard let root = package.onDiskRootURL else { return }
        let provider = Self.cloudProviderName(for: root)
        let now = Date()
        for path in package.pendingDownloads where !activeCloudDownloads.contains(path) {
            if let lastAttempt = cloudDownloadAttempts[path],
               now.timeIntervalSince(lastAttempt) < Self.cloudDownloadRetryInterval {
                continue
            }
            activeCloudDownloads.insert(path)
            cloudDownloadAttempts[path] = now
            let isRetry = syncEntryIDs[path] != nil
            setSyncEntry(
                for: path,
                title: "\(isRetry ? "Retrying" : "Downloading") \(path)",
                message: "Waiting for \(provider) to deliver this file. The document compiles without it until it arrives.",
                level: .downloading
            )
            let url = root.appending(path: path)
            Task { @MainActor in
                defer { activeCloudDownloads.remove(path) }
                do {
                    let bytes = try await CloudFileMaterializer.materialize(fileAt: url)
                    let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
                    setSyncEntry(for: path, title: "Downloaded \(path)", message: "\(size) from \(provider). Added to the document.", level: .info)
                    scheduleExternalReconcile()
                } catch {
                    setSyncEntry(
                        for: path,
                        title: "Could not download \(path)",
                        message: "\(provider) could not provide this file: \(error.localizedDescription) It is not part of the document and was left untouched on disk. Typeset will ask again when the folder changes.",
                        level: .warning
                    )
                }
            }
        }
    }

    /// Adds or updates the sync row for `path`, so a file has one row that
    /// tells its current story rather than a trail of them.
    private func setSyncEntry(for path: String, title: String, message: String, level: DiagnosticLogEntry.Level) {
        if let id = syncEntryIDs[path], let index = syncEntries.firstIndex(where: { $0.id == id }) {
            syncEntries[index].title = title
            syncEntries[index].message = message
            syncEntries[index].level = level
            syncEntries[index].date = Date()
        } else {
            let entry = DiagnosticLogEntry(title: title, message: message, level: level)
            syncEntryIDs[path] = entry.id
            syncEntries.append(entry)
        }
    }

    /// A user-facing name for the service syncing `url`, from where macOS
    /// mounts it: `~/Library/CloudStorage/<Provider>-<account>` for File
    /// Provider apps, `~/Library/Mobile Documents` for iCloud Drive.
    private static func cloudProviderName(for url: URL) -> String {
        let path = url.standardizedFileURL.path
        if path.contains("/Library/Mobile Documents/") {
            return "iCloud Drive"
        }
        if let range = path.range(of: "/Library/CloudStorage/") {
            let domain = path[range.upperBound...].prefix { $0 != "/" }
            let provider = domain.prefix { $0 != "-" }
            if !provider.isEmpty {
                return String(provider)
            }
        }
        return "the cloud service"
    }

    private func select(_ path: String, restoringEditorState: Bool = false, revealing: NSRange? = nil) {
        cancelPendingEditorStateSave()
        selectionExpansionHistory = []
        pendingSyntaxSelection = nil
        selectionExpansionRequestID = UUID()
        do {
            try updateDocumentStateIfChanged { package in
                try package.select(path: path, resettingEditorState: !restoringEditorState)
            }
            selectedPath = path
            selectedFolderPath = nil
            sourceText = document.package.text(for: path)
            languageRequestTask?.cancel()
            languageSyncTask?.cancel()
            // Feed the opened file's text to the language service immediately —
            // its store is otherwise fed only by edits, so signature help and
            // hover on a freshly opened file would query empty text until the
            // first keystroke.
            let openedText = sourceText
            languageSyncTask = Task {
                await languageService.updateFile(path: path, text: openedText)
                guard !Task.isCancelled else { return }
                await refreshLanguageServiceAnnotations(path: path, source: openedText)
            }
            // Restore only from state that was actually loaded from a
            // persisted state file; live `state` may already carry cursor
            // positions from this session's editor activity. Packages without
            // a state file always open at the top.
            let persistedState = document.package.persistedState
            let restoredRange = NSRange(
                location: persistedState?.cursorLocation ?? 0,
                length: persistedState?.cursorLength ?? 0
            )
            // Clear the live navigation selection; the restored caret (if any)
            // is applied through the post-layout restore path below so it lands
            // reliably even on a just-opened document.
            selectedRange = nil
            let shouldRestoreEditorState = restoringEditorState && persistedState?.selectedFile == path
            let restoredSelection: NSRange? = shouldRestoreEditorState
                ? clampedRange(restoredRange, in: sourceText)
                : nil
            sourceSelectionRange = restoredSelection ?? NSRange(location: 0, length: 0)
            sourceCaretLocation = sourceSelectionRange.location
            // When `revealing` is set (jump to a Find match), scroll that
            // range into view. Reopening is different: restore the persisted
            // caret without revealing it, then restore the saved viewport
            // fraction independently so a caret near the end does not pull the
            // editor to the bottom.
            if let revealing {
                requestEditorReveal(clampedRange(revealing, in: sourceText))
            } else if shouldRestoreEditorState, let persistedState {
                requestEditorScrollRestore(
                    persistedState.scrollFraction,
                    selection: restoredSelection
                )
            } else {
                requestEditorScrollRestore(0, selection: NSRange(location: 0, length: 0))
            }
            clearCompletions()
            hoverInfo = nil
            signatureHelp = nil
            dismissedHelpSubjects = []
            referenceLocations = []
            activeEditParagraph = nil
        } catch {
            recordLog("Selection failed", message: error.localizedDescription, level: .error, present: true)
        }
    }

    private func focusSourceEditor() {
        guard selectedFile?.isTextEditable == true else { return }
        #if os(iOS) || os(visionOS)
        // A focused editor blinks its caret and, without a hardware
        // keyboard, brings up the software one.
        guard !ScreenshotMode.isOn else { return }
        #endif
        sourceEditorFocusRequest += 1
    }

    private func toggleParagraphComment() {
        guard selectedFile?.isTextEditable == true, selectedView != .preview else { return }
        commentToggleRequest += 1
    }

    private func updateEditorSelection(_ range: NSRange) {
        let path = selectedPath
        DispatchQueue.main.async {
            guard selectedPath == path else { return }
            if pendingSyntaxSelection == range {
                pendingSyntaxSelection = nil
            } else {
                selectionExpansionHistory = []
                pendingSyntaxSelection = nil
                selectionExpansionRequestID = UUID()
            }
            sourceCaretLocation = range.location
            sourceSelectionRange = range
            if let paragraph = activeEditParagraph {
                let ns = sourceText as NSString
                let caret = min(max(0, range.location), ns.length)
                if ns.lineRange(for: NSRange(location: caret, length: 0)) != paragraph {
                    activeEditParagraph = nil
                }
            }
            applyEditorSelection(range, for: path, allowAutomaticCompletion: false)
        }
    }

    private func applyEditorSelection(
        _ range: NSRange,
        for path: String,
        allowAutomaticCompletion: Bool,
        requestIntelligence: Bool = true,
        clearBoundSelection: Bool = true
    ) {
        guard selectedPath == path else { return }
        guard selectedFile?.isTextEditable == true else { return }
        let range = clampedRange(range, in: sourceText)
        if clearBoundSelection {
            selectedRange = nil
        }
        let nextState = PendingEditorState(
            selectedFile: path,
            cursorLocation: range.location,
            cursorLength: range.length
        )

        // Cursor persistence and language intelligence have different notions
        // of duplication. A repeated click at an unchanged caret does not need
        // another .typesetstate write, but it is a fresh request to reopen
        // signature help or hover documentation.
        if requestIntelligence {
            requestLanguageIntelligence(
                allowAutomaticCompletion: allowAutomaticCompletion,
                selectionRange: range
            )
        }

        if documentEditorStateMatches(nextState) {
            cancelPendingEditorStateSave()
            return
        }
        guard pendingEditorState != nextState else { return }

        pendingEditorState = nextState
        scheduleEditorStateSave()
    }

    /// Asks the editor to restore its scroll to `fraction` (0...1) and, when
    /// given, its caret `selection` — once, after the next layout. Bumping the
    /// token makes the request fire even if the values are unchanged. Routing the
    /// caret through this post-layout path (rather than the live `selectedRange`
    /// binding) makes restore reliable on a freshly opened document.
    private func requestEditorScrollRestore(_ fraction: Double, selection: NSRange? = nil) {
        scrollRestoreFraction = min(1, max(0, fraction.isFinite ? fraction : 0))
        scrollRestoreSelection = selection
        scrollRestoreReveal = false
        scrollRestoreToken += 1
    }

    /// Asks the editor to select `range` and scroll it into view (centered),
    /// rather than restoring a saved fraction. Carried on the same token as a
    /// normal restore so a cross-file "jump to match" can never race the
    /// destination file's restored scroll position.
    private func requestEditorReveal(_ range: NSRange) {
        scrollRestoreSelection = range
        scrollRestoreReveal = true
        scrollRestoreToken += 1
    }

    private func handleEditorScrollFraction(_ fraction: Double) {
        // The editor reports this from the scroll view's bounds-change
        // notification, which can fire synchronously during a SwiftUI update
        // (e.g. a text edit reflows the content). Hop to the next main-actor turn
        // so the debounce state is never written during view update.
        Task { @MainActor in
            pendingScrollFraction = fraction
            scrollSaveTask?.cancel()
            scrollSaveTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                flushPendingScrollFraction()
            }
        }
    }

    private func flushPendingScrollFraction() {
        scrollSaveTask?.cancel()
        scrollSaveTask = nil
        guard let fraction = pendingScrollFraction else { return }
        pendingScrollFraction = nil
        guard abs(document.package.state.scrollFraction - fraction) > 0.0005 else { return }
        updateDocumentStateIfChanged { package in
            package.updateScrollFraction(fraction)
        }
    }

    private var restoredPreviewViewport: PreviewViewport? {
        // Restore only from state loaded from disk; live state starts taking
        // viewport updates from the preview itself well before the first
        // compile finishes, which would clobber the saved spot.
        guard let state = document.package.persistedState else { return nil }
        let viewport = PreviewViewport(
            scale: state.previewScale,
            page: state.previewPage,
            x: state.previewPointX,
            y: state.previewPointY
        )
        return viewport.isMeaningful ? viewport : nil
    }

    private func handlePreviewViewportChange(_ viewport: PreviewViewport) {
        pendingPreviewViewport = viewport
        previewViewportSaveTask?.cancel()
        previewViewportSaveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            flushPendingPreviewViewport()
        }
    }

    private func flushPendingPreviewViewport() {
        previewViewportSaveTask?.cancel()
        previewViewportSaveTask = nil
        guard let viewport = pendingPreviewViewport else { return }
        pendingPreviewViewport = nil
        let state = document.package.state
        let unchanged = abs(state.previewScale - viewport.scale) < 0.0005
            && state.previewPage == viewport.page
            && abs(state.previewPointX - viewport.x) < 0.5
            && abs(state.previewPointY - viewport.y) < 0.5
        guard !unchanged else { return }
        updateDocumentStateIfChanged { package in
            package.updatePreviewViewport(
                scale: viewport.scale,
                page: viewport.page,
                pointX: viewport.x,
                pointY: viewport.y
            )
        }
    }

    private func scheduleEditorStateSave() {
        editorStateSaveTask?.cancel()
        editorStateSaveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            flushPendingEditorState(cancelScheduledTask: false)
        }
    }

    private func flushPendingEditorState(cancelScheduledTask: Bool = true) {
        if cancelScheduledTask {
            editorStateSaveTask?.cancel()
        }
        editorStateSaveTask = nil

        guard let pendingEditorState else { return }
        self.pendingEditorState = nil
        guard !documentEditorStateMatches(pendingEditorState) else { return }

        do {
            try updateDocumentStateIfChanged { package in
                try package.updateEditorState(
                    selectedFile: pendingEditorState.selectedFile,
                    cursorLocation: pendingEditorState.cursorLocation,
                    cursorLength: pendingEditorState.cursorLength
                )
            }
        } catch {
            recordLog("Editor state update failed", message: error.localizedDescription, level: .warning)
        }
    }

    private func cancelPendingEditorStateSave() {
        editorStateSaveTask?.cancel()
        editorStateSaveTask = nil
        pendingEditorState = nil
    }

    private func documentEditorStateMatches(_ editorState: PendingEditorState) -> Bool {
        document.package.state.selectedFile == editorState.selectedFile &&
            document.package.state.cursorLocation == editorState.cursorLocation &&
            document.package.state.cursorLength == editorState.cursorLength
    }

    private func updateExpandedFolders(_ expandedFolders: Set<String>) {
        updateDocumentStateIfChanged { package in
            package.updateExpandedFolders(Array(expandedFolders))
        }
    }

    private func restoreSidebarState() {
        let isVisible = document.package.state.isSidebarVisible
        #if os(macOS)
        columnVisibility = isVisible ? .all : .detailOnly
        #else
        // In compact width the file sidebar is a sheet; don't raise one over
        // the document as it opens. The saved state stays for wider windows.
        isFileSidebarPresented = isVisible && !isCompactWidth
        #endif

        // Restore which panes were visible. An empty/unknown stored value leaves
        // the current default (`.both`) in place.
        if let restoredMode = WorkspaceViewMode(rawValue: document.package.state.viewMode) {
            // Saved showing only its preview, but the preview now has a
            // window of its own: this one shows the source beside it.
            selectedView = isPreviewDetached && restoredMode == .preview ? .both : restoredMode
        }
        applyScreenshotLayout()
    }

    /// The sidebar and panes a screenshot asks for (see `ScreenshotMode`),
    /// over what the document saved. On iPhone the sidebar is a sheet.
    private func applyScreenshotLayout() {
        if ScreenshotMode.sidebarTab != nil {
            #if os(macOS)
            columnVisibility = .all
            #else
            isFileSidebarPresented = true
            #endif
        }
        if let panes = ScreenshotMode.panes {
            selectedView = panes
        }
    }

    /// The log and the caret a screenshot asks for, once the document is up.
    private func applyScreenshotState() {
        if ScreenshotMode.showsLog {
            isLogPresented = true
        }
        if let marker = ScreenshotMode.caretMarker {
            placeScreenshotCaret(after: marker)
        }
        if ScreenshotMode.sketch != nil || ScreenshotMode.selection != nil {
            Task { @MainActor in
                // Once the window has laid out and the toolbar is in it.
                try? await Task.sleep(for: .seconds(1))
                if let text = ScreenshotMode.selection, let found = sourceText.range(of: text) {
                    let selection = NSRange(found, in: sourceText)
                    requestEditorScrollRestore(0, selection: selection)
                    applyEditorSelection(
                        selection, for: selectedPath, allowAutomaticCompletion: false, requestIntelligence: false
                    )
                }
                toggleDrawSymbol()
            }
        }
        #if os(iOS) || os(visionOS)
        if ScreenshotMode.sidebarTab != nil {
            reshowScreenshotInspector()
        }
        #endif
    }

    #if os(iOS) || os(visionOS)
    /// On iPad, the second launch after an install brings the inspector up
    /// hidden though its binding is true, so the sidebar a screenshot asks
    /// for is missing. Taking the inspector down and putting it back up once
    /// the window has laid out shows it.
    private func reshowScreenshotInspector() {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            guard !usesFileSidebarSheet, fileSidebarInspectorPresented else { return }
            fileSidebarInspectorPresented = false
            try? await Task.sleep(for: .milliseconds(500))
            syncFileSidebarPresentation()
        }
    }
    #endif

    /// Puts the caret just after `marker` and shows what the language server
    /// offers there: its completions with `-ScreenshotComplete`, otherwise
    /// the signature help or documentation that comes up by itself as the
    /// caret moves. The server has only just been given the file, so it is
    /// asked once a second until it answers.
    private func placeScreenshotCaret(after marker: String) {
        guard let found = sourceText.range(of: marker) else { return }
        let caret = NSRange(location: NSRange(found, in: sourceText).upperBound, length: 0)
        sourceSelectionRange = caret
        sourceCaretLocation = caret.location
        requestEditorScrollRestore(0, selection: caret)
        if ScreenshotMode.sketch != nil {
            // Draw Symbol shows instead of the help, and on iPad focusing the
            // editor would bring up the keyboard under it.
            #if os(macOS)
            sourceEditorFocusRequest += 1
            #endif
            return
        }
        sourceEditorFocusRequest += 1
        let completes = ScreenshotMode.requestsCompletion
        Task { @MainActor in
            for _ in 0..<30 {
                try? await Task.sleep(for: .seconds(1))
                let answered = completes
                    ? !completionItems.isEmpty
                    : signatureHelp != nil || hoverInfo != nil
                if answered { return }
                requestLanguageIntelligence(
                    forceCompletion: completes,
                    allowAutomaticCompletion: false,
                    selectionRange: caret
                )
            }
        }
    }

    private func persistViewMode(_ mode: WorkspaceViewMode) {
        updateDocumentStateIfChanged { package in
            package.updateViewMode(mode.rawValue)
        }
    }

    private func persistSidebarTab(_ rawValue: String) {
        updateDocumentStateIfChanged { package in
            package.updateSidebarTab(rawValue)
        }
    }

    private func updateSidebarVisibility(_ isVisible: Bool) {
        updateDocumentStateIfChanged { package in
            package.updateSidebarVisibility(isVisible)
        }
    }

    private func setFileSidebarPresented(_ isPresented: Bool) {
        #if os(macOS)
        columnVisibility = isPresented ? .all : .detailOnly
        #else
        isFileSidebarPresented = isPresented
        #endif
        updateSidebarVisibility(isPresented)
    }

    /// The editor's text binding, tied to the file that editor was built for.
    /// Editors report typing one main-queue turn late, and each file gets its
    /// own editor, so a change the outgoing editor queued (an autocorrection
    /// committed as it resigns, say) can arrive after the selection has moved
    /// on. Written straight into `sourceText` it would put the old file's text
    /// in the new file's editor — and from there into the new file.
    private func sourceTextBinding(forEditorAt editorPath: String) -> Binding<String> {
        Binding(
            get: { sourceText },
            set: { newValue in
                guard editorPath == selectedPath else { return }
                sourceText = newValue
            }
        )
    }

    /// A text change from an editor that is no longer the selected file's
    /// (see `sourceTextBinding`): it still belongs to the file it was typed
    /// in, so it goes there, and nowhere near the current editor's state.
    private func applyLateEditorChange(_ text: String, toFileAt path: String) {
        guard document.package.files.contains(where: { $0.path == path && $0.isTextEditable }) else { return }
        let encodedText = Data(text.utf8)
        do {
            try withoutDocumentUndo {
                try document.package.updateFileData(encodedText, for: path)
            }
            syncLanguageServiceFile(path: path, text: text, data: encodedText, selectionRange: nil)
            refreshPreview()
        } catch {
            recordLog("Source update failed", message: error.localizedDescription, level: .error, present: true)
        }
    }

    /// `editorPath` is the file the reporting editor was built for; `nil` for
    /// changes this view makes itself, which are always about the selected file.
    private func updateSource(_ text: String, selectionRange: NSRange? = nil, fromEditorAt editorPath: String? = nil) {
        if let editorPath, editorPath != selectedPath {
            applyLateEditorChange(text, toFileAt: editorPath)
            return
        }
        guard selectedFile?.isTextEditable == true else { return }
        selectionExpansionHistory = []
        pendingSyntaxSelection = nil
        selectionExpansionRequestID = UUID()
        dismissManualLanguageHelp()
        let path = selectedPath
        // Remember which paragraph this edit touched: its error callout is held
        // back until the caret leaves the paragraph.
        let editedText = text as NSString
        let editCaret = min(max(0, selectionRange?.location ?? sourceCaretLocation), editedText.length)
        if let selectionRange {
            sourceSelectionRange = clampedRange(selectionRange, in: text)
            sourceCaretLocation = sourceSelectionRange.location
        }
        activeEditParagraph = editedText.lineRange(for: NSRange(location: editCaret, length: 0))
        if editCaret != drawnInsertionEnd { drawnInsertionEnd = nil }
        if let selectionRange {
            applyEditorSelection(
                selectionRange,
                for: path,
                allowAutomaticCompletion: true,
                requestIntelligence: false,
                clearBoundSelection: false
            )
        }
        do {
            // Encode once and share the immutable Data buffer with both the
            // document package and the language-service workspace. Previously
            // every keystroke encoded the complete source twice on the main
            // actor before either downstream pipeline could make progress.
            let encodedText = Data(text.utf8)
            try withoutDocumentUndo {
                try document.package.updateFileData(encodedText, for: path)
            }
            syncLanguageServiceFile(
                path: path,
                text: text,
                data: encodedText,
                selectionRange: selectionRange,
                allowAutomaticCompletion: drawnInsertionEnd == nil
            )
            refreshPreview()
        } catch {
            recordLog("Source update failed", message: error.localizedDescription, level: .error, present: true)
        }
    }

    /// Applies a selection/view-state mutation to the document only when the
    /// resulting state actually differs. Changing the document's package marks the
    /// document edited and schedules an autosave — so a value-level no-op (like
    /// re-selecting the already-selected file when a document opens) must never
    /// reach it. Opening a document and closing it untouched should
    /// leave the file byte-for-byte alone.
    private func updateDocumentStateIfChanged(_ updates: (inout DocumentPackage) throws -> Void) rethrows {
        // A screenshot leaves the document as it was opened: saving the view
        // state it was given would mark it edited.
        guard !ScreenshotMode.isOn else { return }
        var updated = document.package
        try updates(&updated)
        guard updated.state != document.package.state
            || updated.selectedPath != document.package.selectedPath
            || updated.compileTargetPath != document.package.compileTargetPath
        else { return }
        withoutDocumentUndo {
            document.package = updated
        }
    }

    private func withoutDocumentUndo<T>(_ updates: () throws -> T) rethrows -> T {
        #if os(macOS)
        let shouldReenableUndo = documentUndoManager?.isUndoRegistrationEnabled == true
        if shouldReenableUndo {
            documentUndoManager?.disableUndoRegistration()
        }
        defer {
            if shouldReenableUndo {
                documentUndoManager?.enableUndoRegistration()
            }
        }
        #endif

        return try updates()
    }

    private func refreshPreview() {
        cancelPreviewAutoRetrigger()
        previewNeedsRefresh = true
        startPreviewCompileIfNeeded()
    }

    private func startPreviewCompileIfNeeded() {
        guard !isPreviewCompiling, previewNeedsRefresh else { return }
        previewNeedsRefresh = false
        isPreviewCompiling = true

        previewCompileToken += 1
        let token = previewCompileToken
        let runID = beginDiagnosticRun()
        let package = packageForCompile(document.package)
        let renderer = self.renderer
        previewCompileTask = Task {
            do {
                let preview = try await renderer.previewPDF(package: package)
                await MainActor.run {
                    // Ignore the result if this compile was stopped or
                    // superseded while the renderer was still running.
                    guard token == previewCompileToken else { return }
                    finishPreviewCompile(runID: runID, result: .success(preview))
                }
            } catch {
                await MainActor.run {
                    guard token == previewCompileToken else { return }
                    finishPreviewCompile(runID: runID, result: .failure(error))
                }
            }
        }
    }

    /// Stops the in-flight preview compile. The underlying compile may finish in
    /// the background, but its result is discarded (via the token bump) and the
    /// UI returns to the idle "run" state immediately.
    private func stopPreviewCompile() {
        guard isPreviewCompiling else { return }
        setAutoPreviewEnabled(false)
        previewCompileToken += 1
        previewCompileTask?.cancel()
        previewCompileTask = nil
        previewNeedsRefresh = false
        isPreviewCompiling = false
    }

    private func finishPreviewCompile(runID: UUID, result: Result<PDFPreview, Error>) {
        switch result {
        case .success(let preview):
            previewRevision += 1
            previewPDF = preview
            logEntries.removeAll()
            // A clean compile can still carry warnings — show those (and clear any
            // stale errors) rather than dropping all diagnostics.
            let diagnostics = compilerDiagnostics(from: preview.diagnosticsMessage)
            mergeDiagnostics(diagnostics)
            diagnosticDismissals.forgetFixed(afterSuccessfulCompileReporting: diagnostics)
            scheduleLivePDFExport(preview.data)
            if !didForceInitialPreviewRecompile {
                didForceInitialPreviewRecompile = true
                previewNeedsRefresh = true
            }
        case .failure(let error):
            let parsedDiagnostics = compilerDiagnostics(from: error.localizedDescription)
            if !parsedDiagnostics.isEmpty {
                mergeDiagnostics(parsedDiagnostics)
                recordDiagnostics(parsedDiagnostics, runID: runID, present: true)
            } else {
                recordLog(
                    "Preview compilation failed",
                    message: error.localizedDescription,
                    level: .error,
                    runID: runID,
                    present: true
                )
            }
        }

        previewCompileTask = nil
        isPreviewCompiling = false
        ScreenshotMode.noteCompiled()
        if previewNeedsRefresh {
            startPreviewCompileIfNeeded()
        } else {
            schedulePreviewAutoRetriggerIfNeeded()
        }
    }

    private func setAutoPreviewEnabled(_ enabled: Bool) {
        guard isAutoPreviewEnabled != enabled else { return }
        isAutoPreviewEnabled = enabled
        if enabled {
            if !isPreviewCompiling {
                refreshPreview()
            }
        } else {
            cancelPreviewAutoRetrigger()
        }
    }

    private func schedulePreviewAutoRetriggerIfNeeded() {
        cancelPreviewAutoRetrigger()
        guard isAutoPreviewEnabled, !isPreviewCompiling, !previewNeedsRefresh else { return }
        let delay = Self.clampedPreviewAutoRetriggerDelay(previewAutoRetriggerDelay)
        previewAutoRetriggerTask = Task { @MainActor in
            let nanoseconds = UInt64((delay * 1_000_000_000).rounded())
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled, isAutoPreviewEnabled, !isPreviewCompiling else { return }
            refreshPreview()
        }
    }

    private func cancelPreviewAutoRetrigger() {
        previewAutoRetriggerTask?.cancel()
        previewAutoRetriggerTask = nil
    }

    private static func clampedPreviewAutoRetriggerDelay(_ delay: Double) -> Double {
        min(10, max(0, delay.isFinite ? delay : 0.5))
    }

    private func syncLanguageServiceWorkspace() {
        languageSyncTask?.cancel()
        let documentID = languageServiceDocumentID
        let package = document.package
        Task {
            do {
                let root = try await languageWorkspaceStore.materialize(package: package, documentID: documentID)
                let packageStorage = try TypstPackageStorage.appSupportStorage()
                try packageStorage.createDirectories()
                await languageService.setWorkspace(rootURL: root, compileTarget: package.compileTargetPath)
                await languageService.setPackageStorage(
                    localPackagesURL: packageStorage.localPackagesURL,
                    packageCacheURL: packageStorage.packageCacheURL
                )
                await languageService.setPackageFilePaths(package.files.map(\.path))
                for file in package.files where file.isTextEditable {
                    await languageService.updateFile(path: file.path, text: String(decoding: file.data, as: UTF8.self))
                }
                await refreshLanguageServiceAnnotations()
            } catch {
                await MainActor.run {
                    recordLog("Language service failed", message: error.localizedDescription, level: .warning)
                }
            }
        }
    }

    private func syncLanguageServiceDebugLogging() {
        let isEnabled = lspDebugLoggingEnabled
        Task {
            await languageService.setDebugLoggingEnabled(isEnabled)
        }
    }

    private func syncLanguageServiceFile(
        path: String,
        text: String,
        data: Data? = nil,
        selectionRange: NSRange? = nil,
        allowAutomaticCompletion: Bool = true
    ) {
        let documentID = languageServiceDocumentID
        // Data files and scripts still reach the session — the document reads
        // them at compile time — but they aren't Typst, so nothing downstream
        // should analyze them as if they were.
        let isTypstSource = (path as NSString).pathExtension.lowercased() == "typ"
        languageSyncTask?.cancel()
        languageSyncTask = Task {
            _ = try? await languageWorkspaceStore.updateFile(
                documentID: documentID,
                path: path,
                data: data ?? Data(text.utf8)
            )
            guard !Task.isCancelled else { return }
            await languageService.updateFile(path: path, text: text)
            guard !Task.isCancelled, isTypstSource else { return }
            await requestLanguageIntelligenceForCurrentSelection(
                forceCompletion: false,
                allowAutomaticCompletion: allowAutomaticCompletion,
                selectionRange: selectionRange
            )
            guard !Task.isCancelled else { return }
            await refreshLanguageServiceAnnotations(path: path, source: text)
        }
    }

    private func refreshLanguageServiceAnnotations(path: String? = nil, source: String? = nil) async {
        // Inline diagnostics come solely from the preview compile — the
        // authoritative Typst output, which persists until the next compile.
        // The language server's diagnostics were merged here too, but it runs on
        // every keystroke and returns an empty set while re-analyzing, so it
        // wiped the compile's diagnostics between compiles: the badges flashed
        // in and out instead of persisting.
        let annotationPath = path ?? selectedPath
        let annotationSource = source ?? sourceText
        let ignoreCommands = spellCheckingIgnoresCommands
        let selectedProse = await languageService.proseRanges(
            path: annotationPath,
            ignoringCommandsAndArguments: ignoreCommands
        )
        let symbols = await languageService.documentSymbols(path: annotationPath)
        await MainActor.run {
            guard selectedPath == annotationPath, sourceText == annotationSource else { return }
            sourceProseRanges[annotationPath] = ProseRangeSnapshot(
                source: annotationSource,
                ranges: selectedProse
            )
            documentSymbols = symbols
        }
    }

    /// Jump the editor to a source range chosen from the outline or figure list.
    private func selectSymbolRange(_ range: NSRange) {
        if selectedView == .preview {
            selectedView = isCompactWidth ? .source : .both
        }
        selectedRange = clampedRange(range, in: sourceText)
        focusSourceEditor()
        #if os(iOS) || os(visionOS)
        setFileSidebarPresented(false)
        #endif
    }

    /// Opens `path` (if not already open) and scrolls `range` into view,
    /// centered — used by the Find sidebar to jump to a match in any file.
    private func jumpToSearchMatch(path: String, range: NSRange) {
        if selectedView == .preview {
            selectedView = isCompactWidth ? .source : .both
        }
        if selectedPath != path {
            select(path, revealing: range)
        } else {
            requestEditorReveal(clampedRange(range, in: sourceText))
        }
        focusSourceEditor()
        #if os(iOS) || os(visionOS)
        setFileSidebarPresented(false)
        #endif
    }

    /// Shows the sidebar and switches it to the Find tab, focusing the field.
    private func showFindInFiles() {
        setFileSidebarPresented(true)
        isFindActivationPending = true
    }

    /// Replaces the single occurrence at `range` in `path` with `replacement`.
    /// Verifies the range still matches before editing so a stale result (the
    /// file changed since the search ran) can't corrupt unrelated text.
    private func replaceSearchMatch(
        path: String,
        range: NSRange,
        replacement: String,
        configuration: WorkspaceSearchConfiguration
    ) {
        guard document.package.files.contains(where: { $0.path == path && $0.isTextEditable }) else { return }
        let text = document.package.text(for: path)
        guard let pattern = try? TextSearchPattern(options: configuration.options),
              let resolvedReplacement = pattern.replacement(for: range, in: text, template: replacement) else {
            return
        }
        let newText = (text as NSString).replacingCharacters(in: range, with: resolvedReplacement)
        applyReplacedText(newText, for: path)
    }

    /// Replaces every occurrence of `query` across all text files.
    private func replaceAllSearchMatches(
        replacement: String,
        configuration: WorkspaceSearchConfiguration
    ) {
        guard !configuration.options.query.isEmpty,
              let pattern = try? TextSearchPattern(options: configuration.options) else { return }
        let fileFilter = TextSearchFileFilter(
            including: configuration.includedFiles,
            excluding: configuration.excludedFiles
        )
        let targets = document.package.files
            .filter { $0.isTextEditable && fileFilter.includes(path: $0.path) }
            .map(\.path)
        for path in targets {
            let text = document.package.text(for: path)
            let newText = pattern.replacingAll(in: text, with: replacement)
            guard newText != text else { continue }
            applyReplacedText(newText, for: path)
        }
    }

    /// Writes `newText` back to `path`, routing through the editor when it is the
    /// open file so the change is visible and recompiled, otherwise mutating the
    /// package directly (which schedules the directory write-through).
    private func applyReplacedText(_ newText: String, for path: String) {
        if path == selectedPath {
            sourceText = newText
            updateSource(newText)
        } else {
            do {
                try withoutDocumentUndo {
                    try document.package.updateText(newText, for: path)
                }
            } catch {
                recordLog("Replace failed", message: error.localizedDescription, level: .error, present: true)
            }
        }
    }

    private func requestLanguageIntelligence(
        forceCompletion: Bool = false,
        allowAutomaticCompletion: Bool = true,
        selectionRange: NSRange? = nil
    ) {
        guard !isManualLanguageHelpPresented else {
            typesetLSPDebug("passive request suppressed while manual help is presented")
            return
        }
        // Selection notifications are intentionally deferred by the native text
        // views. Capture the current generation so an already-queued passive
        // request cannot cancel a newer explicit Help menu request.
        let scheduledAgainstRequestID = languageRequestID
        DispatchQueue.main.async {
            guard languageRequestID == scheduledAgainstRequestID else { return }
            performLanguageIntelligenceRequest(
                forceCompletion: forceCompletion,
                allowAutomaticCompletion: allowAutomaticCompletion,
                selectionRange: selectionRange
            )
        }
    }

    private func performLanguageIntelligenceRequest(
        forceCompletion: Bool,
        allowAutomaticCompletion: Bool,
        selectionRange: NSRange?
    ) {
        languageRequestTask?.cancel()
        let requestID = UUID()
        languageRequestID = requestID
        let path = selectedPath
        let range = clampedRange(
            selectionRange ?? selectedRange ?? NSRange(location: document.package.state.cursorLocation, length: document.package.state.cursorLength),
            in: sourceText
        )
        let text = sourceText
        let showsHelp = showHelpAutomatically
        lapseDismissedHelp(at: range.location, in: text)
        languageRequestTask = Task {
            if !forceCompletion {
                try? await Task.sleep(for: .milliseconds(140))
            }
            guard !Task.isCancelled else { return }
            let shouldComplete = forceCompletion || (allowAutomaticCompletion && Self.shouldRequestCompletion(in: text, at: range.location))
            typesetLSPDebug(
                "async request path=\(path) offset=\(range.location) force=\(forceCompletion) auto=\(allowAutomaticCompletion) shouldComplete=\(shouldComplete)"
            )
            let rawCompletions = shouldComplete ? await languageService.completions(path: path, utf16Offset: range.location) : []
            let completions = Self.filteredCompletions(rawCompletions, in: text, at: range.location)
            typesetLSPDebug("async completions raw=\(rawCompletions.count) filtered=\(completions.count)")
            let prefersHover = Self.isFunctionCallee(at: range.location, in: text)
            let signature = showsHelp && completions.isEmpty && !prefersHover
                ? await languageService.signatureHelp(path: path, utf16Offset: range.location)
                : nil
            typesetLSPDebug("async signature=\(signature?.signatures.first?.label ?? "none")")
            let hover: TypstHoverInfo?
            if forceCompletion || !showsHelp || !completions.isEmpty || signature != nil {
                hover = nil
            } else if prefersHover {
                // A deliberate caret placement on a callable is the keyboard
                // equivalent of hovering it. Its reference already begins with
                // the function signature, so do not make the user wait through
                // the additional passive-hover delay.
                hover = await languageService.hover(path: path, utf16Offset: range.location)
            } else {
                try? await Task.sleep(for: .milliseconds(260))
                guard !Task.isCancelled else { return }
                hover = await languageService.hover(path: path, utf16Offset: range.location)
            }
            typesetLSPDebug("async hover=\(hover?.text ?? "none")")
            await MainActor.run {
                guard languageRequestID == requestID, selectedPath == path else { return }
                completionItems = completions
                selectedCompletionIndex = 0
                presentPassiveHelp(
                    signature: signature,
                    hover: Self.filteredHover(hover, in: text),
                    at: range.location,
                    in: text
                )
            }
        }
    }

    private func requestLanguageIntelligenceForCurrentSelection(
        forceCompletion: Bool,
        allowAutomaticCompletion: Bool,
        selectionRange: NSRange? = nil
    ) async {
        guard !isManualLanguageHelpPresented else {
            typesetLSPDebug("direct passive request suppressed while manual help is presented")
            return
        }
        let path = selectedPath
        let range = clampedRange(
            selectionRange ?? selectedRange ?? NSRange(location: document.package.state.cursorLocation, length: document.package.state.cursorLength),
            in: sourceText
        )
        let text = sourceText
        let showsHelp = showHelpAutomatically
        let requestID = UUID()
        await MainActor.run {
            languageRequestID = requestID
            lapseDismissedHelp(at: range.location, in: text)
        }
        let shouldComplete = forceCompletion || (allowAutomaticCompletion && Self.shouldRequestCompletion(in: text, at: range.location))
        typesetLSPDebug(
            "direct request path=\(path) offset=\(range.location) force=\(forceCompletion) auto=\(allowAutomaticCompletion) shouldComplete=\(shouldComplete)"
        )
        let rawCompletions = shouldComplete ? await languageService.completions(path: path, utf16Offset: range.location) : []
        let completions = Self.filteredCompletions(rawCompletions, in: text, at: range.location)
        typesetLSPDebug("direct completions raw=\(rawCompletions.count) filtered=\(completions.count)")
        let prefersHover = Self.isFunctionCallee(at: range.location, in: text)
        let signature = showsHelp && completions.isEmpty && !prefersHover
            ? await languageService.signatureHelp(path: path, utf16Offset: range.location)
            : nil
        typesetLSPDebug("direct signature=\(signature?.signatures.first?.label ?? "none")")
        let hover = showsHelp && completions.isEmpty && signature == nil && !forceCompletion
            ? await languageService.hover(path: path, utf16Offset: range.location)
            : nil
        typesetLSPDebug("direct hover=\(hover?.text ?? "none")")
        await MainActor.run {
            guard languageRequestID == requestID, selectedPath == path else { return }
            completionItems = completions
            selectedCompletionIndex = 0
            presentPassiveHelp(
                signature: signature,
                hover: Self.filteredHover(hover, in: text),
                at: range.location,
                in: text
            )
        }
    }

    /// Shows the help a passive request found — unless automatic help is
    /// turned off (a request already under way when it was is caught here),
    /// or the user dismissed help for the same thing with Escape and the caret
    /// has not left it since (see `dismissLanguageHelp`).
    private func presentPassiveHelp(
        signature: TypstSignatureHelp?,
        hover: TypstHoverInfo?,
        at location: Int,
        in text: String
    ) {
        let subject = TypstHelpSubject(signature: signature, hover: hover, caret: location, in: text)
        if let subject, location == issueNavigationLocation {
            // Help that would cover the issue the caret was just taken to
            // stays away until the caret leaves it, as after Escape.
            dismissedHelpSubjects.insert(subject)
            issueNavigationLocation = nil
        }
        let isHidden = !showHelpAutomatically || subject.map(dismissedHelpSubjects.contains) ?? false
        signatureHelp = isHidden ? nil : signature
        hoverInfo = isHidden ? nil : hover
    }

    /// Forgets the dismissals whose subject the caret has left, so that
    /// coming back to one shows its help again.
    private func lapseDismissedHelp(at location: Int, in text: String) {
        guard !dismissedHelpSubjects.isEmpty else { return }
        dismissedHelpSubjects = dismissedHelpSubjects.filter { $0.contains(caret: location, in: text) }
    }

    /// Escape on a help popover. Passive help is requested again on every
    /// keystroke and caret move, so hiding it alone would last one keystroke:
    /// this also remembers what the help was about, and the popover stays
    /// away until the caret has left that call (or symbol) and come back.
    /// Help for anything else — a call nested inside it, say — still shows.
    private func dismissLanguageHelp() {
        if let subject = TypstHelpSubject(
            signature: signatureHelp,
            hover: hoverInfo,
            caret: sourceCaretLocation,
            in: sourceText
        ) {
            dismissedHelpSubjects.insert(subject)
        }
        dismissManualLanguageHelp()
        signatureHelp = nil
        hoverInfo = nil
    }

    /// Escape (or the close button) on the caret line's error or warning. It
    /// stays marked in the text, but its popup keeps away — on this line and
    /// wherever the same message recurs in the file — until a compile shows
    /// it fixed, or Next Issue goes to it.
    private func dismissCursorDiagnostic() {
        guard let diagnostic = cursorLineDiagnostic else { return }
        diagnosticDismissals.dismiss(diagnostic)
    }

    private func showFunctionHelp(at range: NSRange) {
        requestFunctionInformation(at: range, showSignature: false)
    }

    private func showSignatureHelp(at range: NSRange) {
        requestFunctionInformation(at: range, showSignature: true)
    }

    private func goToDefinition(at requestedRange: NSRange? = nil) {
        guard selectedFile?.isTextEditable == true else { return }
        let path = selectedPath
        let text = sourceText
        let range = languageSymbolRange(requestedRange)
        let offset = min((text as NSString).length, range.location + max(0, range.length - 1))
        referenceLocations = []
        Task { @MainActor in
            await languageService.updateFile(path: path, text: text)
            guard selectedPath == path, sourceText == text else { return }
            guard let location = await languageService.definition(path: path, utf16Offset: offset) else {
                return
            }
            guard selectedPath == path, sourceText == text else { return }
            jumpToSearchMatch(path: location.path, range: location.range)
        }
    }

    /// ⌘-click in the source: to the definition of the symbol clicked, when
    /// it has one somewhere else; otherwise to the spot in the preview that
    /// the clicked text came out at (prose, a built-in function, a
    /// definition itself).
    private func handleCommandClick(at location: Int) {
        guard selectedFile?.isTextEditable == true else { return }
        let path = selectedPath
        let text = sourceText
        guard let symbol = SourceEditorSymbol.range(in: text, at: location) else {
            revealInPreview(path: path, location: location)
            return
        }
        let offset = min((text as NSString).length, symbol.location + max(0, symbol.length - 1))
        referenceLocations = []
        Task { @MainActor in
            await languageService.updateFile(path: path, text: text)
            guard selectedPath == path, sourceText == text else { return }
            let definition = await languageService.definition(path: path, utf16Offset: offset)
            guard selectedPath == path, sourceText == text else { return }
            if let definition,
               definition.path != path || NSIntersectionRange(definition.range, symbol).length == 0 {
                jumpToSearchMatch(path: definition.path, range: definition.range)
            } else {
                revealInPreview(path: path, location: location)
            }
        }
    }

    private func revealInPreview(path: String, location: Int) {
        // Where only the source shows (by choice, or on a phone), the
        // preview comes up for it.
        if resolvedView == .source {
            selectedView = isCompactWidth ? .preview : .both
        }
        previewRevealRequest = PreviewRevealRequest(
            id: (previewRevealRequest?.id ?? 0) + 1, path: path, location: location
        )
    }

    private func findReferences(at requestedRange: NSRange? = nil) {
        guard selectedFile?.isTextEditable == true else { return }
        let range = languageSymbolRange(requestedRange)
        completionItems = []
        hoverInfo = nil
        signatureHelp = nil
        referenceLocations = []
        let rawSymbol = (sourceText as NSString).substring(with: range)
        let filter = rawSymbol.trimmingCharacters(
            in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "@<>"))
        )
        pendingReferenceFilter = filter
        setFileSidebarPresented(true)
    }

    private func beginSymbolRename(at requestedRange: NSRange? = nil) {
        guard selectedFile?.isTextEditable == true else { return }
        let path = selectedPath
        let text = sourceText
        let range = languageSymbolRange(requestedRange)
        let offset = min((text as NSString).length, range.location + max(0, range.length - 1))
        completionItems = []
        hoverInfo = nil
        signatureHelp = nil
        referenceLocations = []
        codeActions = []

        Task { @MainActor in
            await languageService.updateFile(path: path, text: text)
            guard selectedPath == path, sourceText == text else { return }
            guard let preparation = await languageService.prepareRename(
                path: path,
                utf16Offset: offset
            ) else {
                recordLog(
                    "Rename unavailable",
                    message: "The selected symbol cannot be renamed.",
                    level: .warning
                )
                return
            }
            guard selectedPath == path, sourceText == text else { return }
            pendingSymbolRename = PendingSymbolRename(
                path: path,
                source: text,
                offset: offset,
                preparation: preparation
            )
        }
    }

    private func performSymbolRename(_ request: PendingSymbolRename, newName: String) {
        Task { @MainActor in
            guard selectedPath == request.path, sourceText == request.source else {
                recordLog(
                    "Rename canceled",
                    message: "The source changed before the rename could be applied.",
                    level: .warning
                )
                return
            }
            await languageService.updateFile(path: request.path, text: request.source)
            guard let workspaceEdit = await languageService.rename(
                path: request.path,
                utf16Offset: request.offset,
                newName: newName
            ) else {
                recordLog(
                    "Rename failed",
                    message: "“\(newName)” is not a valid name for this symbol.",
                    level: .warning
                )
                return
            }
            guard selectedPath == request.path, sourceText == request.source else { return }
            await applySymbolRename(workspaceEdit, request: request, newName: newName)
        }
    }

    private func applySymbolRename(
        _ workspaceEdit: TypstWorkspaceTextEdit,
        request: PendingSymbolRename,
        newName: String
    ) async {
        var updatedTexts: [String: String] = [:]
        for fileEdit in workspaceEdit.files {
            guard document.package.files.contains(where: {
                $0.path == fileEdit.path && $0.isTextEditable
            }) else {
                recordLog(
                    "Rename failed",
                    message: "The file “\(fileEdit.path)” is no longer available.",
                    level: .warning
                )
                return
            }
            let text = fileEdit.path == selectedPath
                ? sourceText
                : document.package.text(for: fileEdit.path)
            guard let updated = Self.applying(fileEdit.edits, to: text) else {
                recordLog(
                    "Rename failed",
                    message: "A source file changed while references were being resolved.",
                    level: .warning
                )
                return
            }
            updatedTexts[fileEdit.path] = updated
        }

        guard let activeFileEdit = workspaceEdit.files.first(where: { $0.path == selectedPath }),
              let activeEditorEdit = Self.combinedEditorEdit(
                activeFileEdit.edits,
                in: sourceText,
                selectedSourceRange: request.preparation.range,
                newName: newName
              ) else {
            recordLog(
                "Rename failed",
                message: "No editable reference was found in the current file.",
                level: .warning
            )
            return
        }

        do {
            for (path, text) in updatedTexts where path != selectedPath {
                try withoutDocumentUndo {
                    try document.package.updateText(text, for: path)
                }
            }
        } catch {
            recordLog("Rename failed", message: error.localizedDescription, level: .error, present: true)
            return
        }

        let documentID = languageServiceDocumentID
        for (path, text) in updatedTexts {
            _ = try? await languageWorkspaceStore.updateFile(
                documentID: documentID,
                path: path,
                data: Data(text.utf8)
            )
            await languageService.updateFile(path: path, text: text)
        }

        textReplacementToken += 1
        textReplacement = EditorTextReplacement(
            token: textReplacementToken,
            edit: activeEditorEdit
        )
        focusSourceEditor()
    }

    private static func applying(_ edits: [TypstTextEdit], to text: String) -> String? {
        let sorted = edits.sorted { lhs, rhs in
            lhs.range.location == rhs.range.location
                ? lhs.range.length < rhs.range.length
                : lhs.range.location < rhs.range.location
        }
        let length = (text as NSString).length
        var previousEnd = 0
        for edit in sorted {
            guard edit.range.location >= previousEnd,
                  edit.range.location >= 0,
                  NSMaxRange(edit.range) <= length else { return nil }
            previousEnd = NSMaxRange(edit.range)
        }
        let mutable = NSMutableString(string: text)
        for edit in sorted.reversed() {
            mutable.replaceCharacters(in: edit.range, with: edit.text)
        }
        return mutable as String
    }

    private static func combinedEditorEdit(
        _ edits: [TypstTextEdit],
        in text: String,
        selectedSourceRange: NSRange,
        newName: String
    ) -> SourceEditorTextEdit? {
        let sorted = edits.sorted { $0.range.location < $1.range.location }
        guard !sorted.isEmpty, applying(sorted, to: text) != nil else { return nil }
        let start = sorted[0].range.location
        let end = sorted.map { NSMaxRange($0.range) }.max() ?? start
        let envelope = NSRange(location: start, length: end - start)
        let original = (text as NSString).substring(with: envelope)
        let replacement = NSMutableString(string: original)
        for edit in sorted.reversed() {
            replacement.replaceCharacters(
                in: NSRange(
                    location: edit.range.location - envelope.location,
                    length: edit.range.length
                ),
                with: edit.text
            )
        }

        let selectedEdit = sorted.first { edit in
            edit.range == selectedSourceRange
                || NSIntersectionRange(edit.range, selectedSourceRange).length > 0
        } ?? sorted[0]
        let precedingDelta = sorted
            .prefix { $0.range.location < selectedEdit.range.location }
            .reduce(0) { delta, edit in
                delta + (edit.text as NSString).length - edit.range.length
            }
        let nextSelection = NSRange(
            location: selectedEdit.range.location + precedingDelta,
            length: (newName as NSString).length
        )
        return SourceEditorTextEdit(
            replacementRange: envelope,
            replacementText: replacement as String,
            selectedRange: nextSelection
        )
    }

    private func languageSymbolRange(_ requestedRange: NSRange?) -> NSRange {
        if let requestedRange {
            return clampedRange(requestedRange, in: sourceText)
        }
        return SourceEditorSymbol.range(in: sourceText, at: sourceSelectionRange.location)
            ?? clampedRange(sourceSelectionRange, in: sourceText)
    }

    private func expandSelection(from requestedRange: NSRange? = nil) {
        guard selectedFile?.isTextEditable == true else { return }
        let path = selectedPath
        let text = sourceText
        let current = clampedRange(requestedRange ?? sourceSelectionRange, in: text)
        let requestID = UUID()
        selectionExpansionRequestID = requestID
        dismissManualLanguageHelp()
        codeActions = []
        referenceLocations = []

        Task { @MainActor in
            await languageService.updateFile(path: path, text: text)
            let ranges = await languageService.selectionRanges(path: path, range: current)
            guard selectionExpansionRequestID == requestID,
                  selectedPath == path,
                  sourceText == text,
                  sourceSelectionRange == current else { return }
            guard let next = ranges.first(where: { candidate in
                candidate != current
                    && candidate.location <= current.location
                    && NSMaxRange(candidate) >= NSMaxRange(current)
            }) else { return }
            selectionExpansionHistory.append(current)
            applySyntaxSelection(next)
        }
    }

    private func shrinkSelection() {
        selectionExpansionRequestID = UUID()
        guard let previous = selectionExpansionHistory.popLast() else { return }
        dismissManualLanguageHelp()
        codeActions = []
        referenceLocations = []
        applySyntaxSelection(previous)
    }

    private func applySyntaxSelection(_ range: NSRange) {
        let range = clampedRange(range, in: sourceText)
        pendingSyntaxSelection = range
        sourceSelectionRange = range
        sourceCaretLocation = range.location
        selectedRange = range
        focusSourceEditor()
    }

    private func selectReferenceLocation(_ location: TypstSourceLocation) {
        referenceLocations = []
        jumpToSearchMatch(path: location.path, range: location.range)
    }

    private func showCodeActions(at requestedRange: NSRange? = nil) {
        guard selectedFile?.isTextEditable == true else { return }
        let path = selectedPath
        let text = sourceText
        let range = clampedRange(requestedRange ?? sourceSelectionRange, in: text)
        completionItems = []
        selectedCompletionIndex = 0
        hoverInfo = nil
        signatureHelp = nil
        referenceLocations = []
        codeActions = []
        Task { @MainActor in
            await languageService.updateFile(path: path, text: text)
            guard selectedPath == path, sourceText == text else { return }
            codeActions = await languageService.codeActions(path: path, range: range)
        }
    }

    private func applyCodeAction(_ action: TypstCodeAction) {
        let edit = action.edit
        let selection = clampedRange(sourceSelectionRange, in: sourceText)
        let replacementLength = (edit.text as NSString).length
        let nextSelection = transformedSelection(
            selection,
            replacing: edit.range,
            withLength: replacementLength
        )
        codeActions = []
        textReplacementToken += 1
        textReplacement = EditorTextReplacement(
            token: textReplacementToken,
            edit: SourceEditorTextEdit(
                replacementRange: edit.range,
                replacementText: edit.text,
                selectedRange: nextSelection
            )
        )
        focusSourceEditor()
    }

    private func formatSource(selectionOnly: Bool) {
        guard selectedFile?.isTextEditable == true else { return }
        let path = selectedPath
        let text = sourceText
        let selection = clampedRange(sourceSelectionRange, in: text)
        guard !selectionOnly || selection.length > 0 else { return }
        Task { @MainActor in
            await languageService.updateFile(path: path, text: text)
            guard selectedPath == path, sourceText == text else { return }
            guard let edit = await languageService.format(
                path: path,
                range: selectionOnly ? selection : nil
            ) else { return }
            guard selectedPath == path, sourceText == text else { return }
            let replacementLength = (edit.text as NSString).length
            let nextSelection = selectionOnly
                ? NSRange(location: edit.range.location, length: replacementLength)
                : transformedSelection(selection, replacing: edit.range, withLength: replacementLength)
            textReplacementToken += 1
            textReplacement = EditorTextReplacement(
                token: textReplacementToken,
                edit: SourceEditorTextEdit(
                    replacementRange: edit.range,
                    replacementText: edit.text,
                    selectedRange: nextSelection
                )
            )
            focusSourceEditor()
        }
    }

    private func transformedSelection(
        _ selection: NSRange,
        replacing range: NSRange,
        withLength replacementLength: Int
    ) -> NSRange {
        let delta = replacementLength - range.length
        func transform(_ position: Int) -> Int {
            if position <= range.location { return position }
            if position >= NSMaxRange(range) { return max(0, position + delta) }
            return range.location + min(replacementLength, position - range.location)
        }
        let start = transform(selection.location)
        let end = transform(NSMaxRange(selection))
        return NSRange(location: start, length: max(0, end - start))
    }

    private func requestFunctionInformation(at range: NSRange, showSignature: Bool) {
        guard selectedFile?.isTextEditable == true else { return }
        languageRequestTask?.cancel()
        let path = selectedPath
        let text = sourceText
        let range = clampedRange(range, in: text)
        let offset = min(
            (text as NSString).length,
            range.location + max(0, range.length - 1)
        )
        let requestID = UUID()
        isManualLanguageHelpPresented = true
        // Asking for help outright takes back an earlier Escape.
        dismissedHelpSubjects = []
        languageRequestID = requestID
        sourceCaretLocation = offset
        completionItems = []
        selectedCompletionIndex = 0
        hoverInfo = nil
        signatureHelp = nil
        typesetLSPDebug(
            "manual \(showSignature ? "signature" : "hover") request path=\(path) range=\(range.location)..<\(NSMaxRange(range)) offset=\(offset)"
        )
        languageRequestTask = Task {
            // Context-menu help should describe the editor snapshot that
            // produced the clicked range. A pending debounced file sync can
            // otherwise leave the language session one edit behind.
            await languageService.updateFile(path: path, text: text)
            guard !Task.isCancelled else { return }
            if showSignature {
                let result = await languageService.signatureHelp(path: path, utf16Offset: offset)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard isManualLanguageHelpPresented,
                          languageRequestID == requestID,
                          selectedPath == path else { return }
                    typesetLSPDebug("manual signature result=\(result?.signatures.first?.label ?? "none")")
                    signatureHelp = result
                    if result == nil {
                        isManualLanguageHelpPresented = false
                    }
                }
            } else {
                var result = await languageService.hover(path: path, utf16Offset: offset)
                if result == nil {
                    let fallback = await languageService.signatureHelp(path: path, utf16Offset: offset)
                    result = Self.hoverInfo(from: fallback, range: range)
                }
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard isManualLanguageHelpPresented,
                          languageRequestID == requestID,
                          selectedPath == path else { return }
                    let hover = Self.filteredHover(result, in: text)
                    typesetLSPDebug("manual hover result=\(hover?.text.prefix(120) ?? "none")")
                    hoverInfo = hover
                    if hover == nil {
                        isManualLanguageHelpPresented = false
                    }
                }
            }
        }
    }

    private func dismissManualLanguageHelp() {
        guard isManualLanguageHelpPresented else { return }
        typesetLSPDebug("manual help dismissed by editor interaction")
        isManualLanguageHelpPresented = false
        languageRequestTask?.cancel()
        hoverInfo = nil
        signatureHelp = nil
    }

    private static func filteredHover(_ hover: TypstHoverInfo?, in _: String) -> TypstHoverInfo? {
        // Semantic filtering belongs to the language service. Rechecking with a
        // same-line Swift heuristic dropped legitimate symbols inside multiline
        // code blocks even after the language service had identified them as code.
        hover
    }

    private static func hoverInfo(
        from help: TypstSignatureHelp?,
        range: NSRange
    ) -> TypstHoverInfo? {
        guard let help, !help.signatures.isEmpty else { return nil }
        let index = min(max(0, help.activeSignature), help.signatures.count - 1)
        let signature = help.signatures[index]
        var sections = ["```typst\n\(signature.label)\n```"]
        if !signature.documentation.isEmpty {
            sections.append(signature.documentation)
        }
        for parameter in signature.parameters where !parameter.documentation.isEmpty {
            sections.append("**\(parameter.label)**\n\(parameter.documentation)")
        }
        return TypstHoverInfo(range: range, text: sections.joined(separator: "\n\n"))
    }


    private func insertCompletion(_ item: TypstCompletionItem) {
        guard selectedFile?.isTextEditable == true else { return }
        let range = clampedRange(
            item.replacementRange ?? completionReplacementRange(in: sourceText, at: document.package.state.cursorLocation),
            in: sourceText
        )
        let nsText = sourceText as NSString
        let insertion = completionInsertion(item, for: range, in: sourceText)
        sourceText = nsText.replacingCharacters(in: range, with: insertion.text)
        let newRange = NSRange(
            location: range.location + insertion.selectionRange.location,
            length: insertion.selectionRange.length
        )
        selectedRange = newRange
        updateSource(sourceText, selectionRange: newRange)
        clearCompletions()
    }

    private func insertFigure() {
        requestSnippetInsertion(
            template: figureInsertTemplate,
            fallback: SourceEditorDropSnippet.defaultFigureTemplate
        )
    }

    private func insertTable() {
        requestSnippetInsertion(
            template: tableInsertTemplate,
            fallback: SourceEditorDropSnippet.defaultTableTemplate
        )
    }

    /// Adds a Python generator script to the package and wires it into the
    /// document. The script runs inside the compiler through the `pyrunner`
    /// package, so the document recompiles against fresh output whenever the
    /// script is edited — no external interpreter, and it works on iOS too.
    private func insertPythonScript() {
        guard selectedFile?.isTextEditable == true else { return }
        let existing = document.package.files.first { $0.path == ScriptedDocument.scriptPath }
        if existing == nil {
            do {
                _ = try document.package.addFile(
                    named: ScriptedDocument.scriptPath,
                    data: Data(ScriptedDocument.starterScript.utf8)
                )
            } catch {
                recordLog(
                    "Add script failed",
                    message: error.localizedDescription,
                    level: .error,
                    present: true
                )
                return
            }
        }
        requestSnippetInsertion(
            template: ScriptedDocument.documentSnippet,
            fallback: ScriptedDocument.documentSnippet
        )
    }

    /// Hands the insertion to the editor (via a one-shot request) so it goes
    /// through the text view: the edit is undoable and wraps the live selection.
    private func requestSnippetInsertion(template: String, fallback: String) {
        guard selectedFile?.isTextEditable == true else { return }
        showSourceForInsertion()
        focusSourceEditor()
        snippetInsertionToken += 1
        snippetInsertion = EditorSnippetInsertion(
            token: snippetInsertionToken,
            template: template,
            fallback: fallback
        )
    }

    /// Something is about to go into the source, so it has to be showing.
    private func showSourceForInsertion() {
        if selectedView == .preview {
            selectedView = isCompactWidth ? .source : .both
        }
    }

    /// Puts what was drawn where the caret is, or in place of the selection,
    /// written as the text around it calls for.
    private func insertDrawing(_ drawing: DrawnInsertion) {
        guard let selectedFile, selectedFile.isTextEditable else { return }
        var range = currentEditorRange
        if case .change(let expression, _) = drawing {
            // It may have been edited from elsewhere in the meantime. Then
            // the popover stays, for the drawing to be copied or dragged out.
            guard expression.range.upperBound <= sourceText.utf16.count,
                  (sourceText as NSString).substring(with: expression.range) == expression.source else { return }
            range = expression.range
        }
        isDrawSymbolPresented = false
        let context = selectedFile.isTypstSource
            ? TypstInsertionContext(in: sourceText, at: range.location)
            : .literal
        let insertion = switch drawing {
        case .symbol(let symbol):
            TypstInsertion.text(for: symbol, in: sourceText, replacing: range, context: context)
        case .equation(let equation):
            TypstInsertion.text(forEquation: equation, in: sourceText, replacing: range, context: context)
        case .change(let expression, let equation):
            TypstInsertion.text(
                forEquation: expression.replacement(equation), in: sourceText, replacing: range, context: .math
            )
        }
        showSourceForInsertion()
        focusSourceEditor()
        let end = range.location + (insertion as NSString).length
        drawnInsertionEnd = end
        textReplacementToken += 1
        textReplacement = EditorTextReplacement(
            token: textReplacementToken,
            edit: SourceEditorTextEdit(
                replacementRange: range,
                replacementText: insertion,
                selectedRange: NSRange(location: end, length: 0)
            )
        )
    }

    private func moveCompletionSelection(by delta: Int) {
        guard !completionItems.isEmpty else { return }
        let visibleCount = min(completionItems.count, 8)
        selectedCompletionIndex = (selectedCompletionIndex + delta + visibleCount) % visibleCount
    }

    private func acceptSelectedCompletion() {
        guard !completionItems.isEmpty else { return }
        insertCompletion(completionItems[min(selectedCompletionIndex, completionItems.count - 1)])
    }

    private var findMatchRanges: [NSRange] {
        guard let pattern = try? TextSearchPattern(options: findOptions) else { return [] }
        return pattern.occurrences(in: sourceText).occurrences.map(\.range)
    }

    private var findOptions: TextSearchOptions {
        TextSearchOptions(
            query: findText,
            isCaseSensitive: findIsCaseSensitive,
            isWholeWord: findIsWholeWord,
            usesRegularExpression: findUsesRegularExpression
        )
    }

    private var findPatternError: String? {
        guard !findText.isEmpty else { return nil }
        do {
            _ = try TextSearchPattern(options: findOptions)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private var currentFindMatchDisplayIndex: Int? {
        let range = currentEditorRange
        return findMatchRanges.firstIndex { NSEqualRanges($0, range) }.map { $0 + 1 }
    }

    private var currentEditorRange: NSRange {
        if let pendingEditorState, pendingEditorState.selectedFile == selectedPath {
            return clampedRange(
                NSRange(location: pendingEditorState.cursorLocation, length: pendingEditorState.cursorLength),
                in: sourceText
            )
        }

        return clampedRange(
            selectedRange ?? NSRange(
                location: document.package.state.cursorLocation,
                length: document.package.state.cursorLength
            ),
            in: sourceText
        )
    }

    private func showFindReplace() {
        guard selectedFile?.isTextEditable == true else { return }
        if selectedView == .preview {
            selectedView = .source
        }

        let range = currentEditorRange
        if range.length > 0 {
            findText = (sourceText as NSString).substring(with: range)
        }
        #if os(macOS)
        // With nothing selected, start from what was last searched for,
        // here or in another app.
        if range.length == 0, findText.isEmpty, let shared = FindPasteboard.string {
            findText = shared
        }
        FindPasteboard.string = findText
        #endif
        isFindReplacePresented = true
        findFocusRequest += 1
        selectFirstFindMatch()
    }

    /// ⌘E: makes the selection the search term, here and for the next app's
    /// Find, without opening the panel.
    private func useSelectionForFind() {
        let range = currentEditorRange
        guard selectedFile?.isTextEditable == true, range.length > 0 else { return }
        findText = (sourceText as NSString).substring(with: range)
        #if os(macOS)
        FindPasteboard.string = findText
        #endif
    }

    private func selectFirstFindMatch() {
        guard isFindReplacePresented, !findText.isEmpty else { return }
        selectFindMatch(startingAt: currentEditorRange.location, direction: .next)
    }

    private func selectFindMatch(direction: FindDirection) {
        guard selectedFile?.isTextEditable == true else { return }
        if !isFindReplacePresented {
            showFindReplace()
            return
        }

        let range = currentEditorRange
        let startLocation: Int
        switch direction {
        case .next:
            startLocation = range.length > 0 ? NSMaxRange(range) : range.location
        case .previous:
            startLocation = range.location
        }
        selectFindMatch(startingAt: startLocation, direction: direction)
    }

    private func selectFindMatch(startingAt location: Int, direction: FindDirection) {
        let ranges = findMatchRanges
        guard !ranges.isEmpty else { return }

        let clampedLocation = min(max(0, location), (sourceText as NSString).length)
        let targetRange: NSRange
        switch direction {
        case .next:
            targetRange = ranges.first { $0.location >= clampedLocation } ?? ranges[0]
        case .previous:
            targetRange = ranges.last { NSMaxRange($0) <= clampedLocation } ?? ranges[ranges.count - 1]
        }

        selectedRange = targetRange
        clearCompletions()
        hoverInfo = nil
        signatureHelp = nil
    }

    private func replaceCurrentFindMatch() {
        guard selectedFile?.isTextEditable == true, !findText.isEmpty else { return }
        guard let pattern = try? TextSearchPattern(options: findOptions) else { return }
        let ranges = findMatchRanges
        guard !ranges.isEmpty else { return }

        let current = currentEditorRange
        let replacementRange = ranges.first { NSEqualRanges($0, current) }
            ?? ranges.first { $0.location >= current.location }
            ?? ranges[0]
        guard let resolvedReplacement = pattern.replacement(
            for: replacementRange,
            in: sourceText,
            template: replaceText
        ) else { return }
        let nsText = sourceText as NSString
        sourceText = nsText.replacingCharacters(in: replacementRange, with: resolvedReplacement)

        let nextLocation = replacementRange.location + (resolvedReplacement as NSString).length
        updateSource(sourceText, selectionRange: NSRange(location: nextLocation, length: 0))
        DispatchQueue.main.async {
            self.selectFindMatch(startingAt: nextLocation, direction: .next)
        }
    }

    private func replaceAllFindMatches() {
        guard selectedFile?.isTextEditable == true, !findText.isEmpty else { return }
        guard let pattern = try? TextSearchPattern(options: findOptions) else { return }
        let ranges = findMatchRanges
        guard !ranges.isEmpty else { return }

        sourceText = pattern.replacingAll(in: sourceText, with: replaceText)
        let newRange = NSRange(location: min(ranges[0].location, (sourceText as NSString).length), length: 0)
        selectedRange = newRange
        updateSource(sourceText, selectionRange: newRange)
    }

    private func clearCompletions() {
        languageRequestTask?.cancel()
        isManualLanguageHelpPresented = false
        completionItems = []
        selectedCompletionIndex = 0
        signatureHelp = nil
        hoverInfo = nil
    }

    /// Next Issue and Previous Issue: moves the caret to the next line (or
    /// file) with an error or warning and shows its popup, even one that was
    /// dismissed — going there asks to see it.
    private func goToIssue(_ direction: TypstDiagnosticNavigator.Direction) {
        let isEditingText = selectedFile?.isTextEditable == true
        // From a file with no text of its own, start before the compile
        // target's first line.
        let file = isEditingText ? selectedPath : document.package.compileTargetPath
        guard let target = TypstDiagnosticNavigator.target(
            direction,
            from: isEditingText ? sourceCaretLocation : -1,
            in: file,
            diagnostics: sourceDiagnostics.values.flatMap { $0 },
            fileOrder: [document.package.compileTargetPath],
            text: { $0 == selectedPath ? sourceText : document.package.text(for: $0) }
        ) else { return }
        diagnosticDismissals.restore(target)
        activeEditParagraph = nil
        issueNavigationLocation = clampedRange(target.range, in: document.package.text(for: target.file)).location
        seekToDiagnostic(target, closingLog: false)
    }

    private var hasIssues: Bool {
        sourceDiagnostics.values.contains { !$0.isEmpty }
    }

    /// Jumps the editor to a diagnostic, opening its file first when needed.
    /// Travels the same reveal path as the preview seek: re-selecting a file
    /// resets it to the top after layout, so a caret written through the live
    /// binding here only survived by being deferred a run-loop turn.
    private func seekToDiagnostic(_ diagnostic: TypstSourceDiagnostic, closingLog: Bool = true) {
        if selectedView == .preview {
            selectedView = .source
        }
        let target = clampedRange(diagnostic.range, in: document.package.text(for: diagnostic.file))
        if selectedPath != diagnostic.file {
            select(diagnostic.file, revealing: target)
            // `select` has already reported a missing file; leave the log up.
            guard selectedPath == diagnostic.file else { return }
        } else {
            requestEditorReveal(target)
        }
        focusSourceEditor()
        guard closingLog else { return }
        withAccessibleAnimation(.snappy(duration: 0.24)) {
            isLogPresented = false
        }
    }

    private func completionReplacementRange(in text: String, at location: Int) -> NSRange {
        let nsText = text as NSString
        let clampedLocation = min(max(0, location), nsText.length)
        var start = clampedLocation
        while start > 0, Self.isCompletionCharacter(nsText.character(at: start - 1)) {
            start -= 1
        }
        return NSRange(location: start, length: clampedLocation - start)
    }

    private static func filteredCompletions(_ completions: [TypstCompletionItem], in text: String, at location: Int) -> [TypstCompletionItem] {
        let nsText = text as NSString
        let range = completionFilterRange(in: nsText, at: location)
        let typedPrefix = range.length > 0 ? nsText.substring(with: range) : ""
        // Package machinery (elembic, lilaq, …) publishes `__`-prefixed internal
        // labels and symbols; they're never something a user wants to reference.
        let visible = completions.filter { !$0.label.hasPrefix("__") }
        return TypstCompletionRanking.filteredAndSorted(visible, typedPrefix: typedPrefix)
    }

    private static func completionFilterRange(in nsText: NSString, at location: Int) -> NSRange {
        let clampedLocation = min(max(0, location), nsText.length)
        var start = clampedLocation
        while start > 0, isCompletionCharacter(nsText.character(at: start - 1)) {
            start -= 1
        }
        return NSRange(location: start, length: clampedLocation - start)
    }

    private func completionInsertion(_ item: TypstCompletionItem, for range: NSRange, in text: String) -> TypstResolvedCompletionInsertion {
        let resolved = TypstCompletionSnippet.resolve(item.insertText, format: item.insertTextFormat)
        let nsText = text as NSString
        guard range.location > 0,
              nsText.character(at: range.location - 1) == 35,
              resolved.text.hasPrefix("#") else {
            return resolved
        }
        return TypstResolvedCompletionInsertion(
            text: String(resolved.text.dropFirst()),
            selectionRange: NSRange(
                location: max(0, resolved.selectionRange.location - 1),
                length: resolved.selectionRange.length
            )
        )
    }

    private static func shouldRequestCompletion(in text: String, at location: Int) -> Bool {
        let nsText = text as NSString
        let clampedLocation = min(max(0, location), nsText.length)
        guard clampedLocation > 0 else { return false }
        let previous = nsText.character(at: clampedLocation - 1)
        // Sigils request completions immediately: `#` opens the function list,
        // `@` the label/bibliography references (document-aware).
        guard isCompletionCharacter(previous) || previous == 35 || previous == 64 else {
            return false
        }

        let prefixLength = completionPrefixLength(in: nsText, endingAt: clampedLocation)
        let prefixStart = clampedLocation - prefixLength
        let isCommandCandidate: Bool
        if prefixStart > 0 {
            let sigil = nsText.character(at: prefixStart - 1)
            isCommandCandidate = sigil == 35 || sigil == 64
        } else {
            isCommandCandidate = false
        }
        // A bare sigil (`#` / `@`, prefix length 0) is itself a request.
        guard prefixLength >= (isCommandCandidate ? 0 : 2) else { return false }

        let prefixRange = NSRange(location: clampedLocation - prefixLength, length: prefixLength)
        if isCodeContext(for: prefixRange, in: text) {
            return true
        }
        return isMarkupCompletionContext(for: prefixRange, in: text)
    }

    /// A caret on a function's name requests reference hover; a caret inside
    /// its parentheses requests signature help. This mirrors editor LSP clients
    /// and keeps the compact signature from masking the full function docs.
    private static func isFunctionCallee(at location: Int, in text: String) -> Bool {
        // Whether this syntactic call-shaped token is actually Typst code is a
        // semantic question. Let the language service decide; its syntax tree
        // correctly handles multiline code blocks, strings, and markup prose.
        TypstHelpSubject.calleeOpenParen(at: location, in: text) != nil
    }

    private static func completionPrefixLength(in nsText: NSString, endingAt location: Int) -> Int {
        var start = location
        while start > 0, isCompletionCharacter(nsText.character(at: start - 1)) {
            start -= 1
        }
        return location - start
    }

    private static func isCodeContext(for range: NSRange, in text: String) -> Bool {
        let nsText = text as NSString
        let length = nsText.length
        guard length > 0 else { return false }
        let location = min(max(0, range.location), length)
        let lineRange = nsText.lineRange(for: NSRange(location: location, length: 0))
        let line = nsText.substring(with: lineRange)
        let prefixLength = max(0, location - lineRange.location)
        let linePrefix = (line as NSString).substring(to: min(prefixLength, (line as NSString).length))
        let trimmedPrefix = linePrefix.trimmingCharacters(in: .whitespaces)

        if trimmedPrefix.hasPrefix("#") || trimmedPrefix.hasPrefix("//") {
            return true
        }
        if linePrefix.contains("#") || linePrefix.contains("@") {
            return true
        }

        var cursor = location
        while cursor > lineRange.location {
            cursor -= 1
            let character = nsText.character(at: cursor)
            if CharacterSet.whitespacesAndNewlines.contains(UnicodeScalar(character) ?? "\0") {
                continue
            }
            return character == 35 || character == 46 || character == 64 || character == 60
        }
        return false
    }

    private static func isMarkupCompletionContext(for range: NSRange, in text: String) -> Bool {
        let nsText = text as NSString
        let length = nsText.length
        guard length > 0 else { return false }
        let location = min(max(0, range.location), length)
        let lineRange = nsText.lineRange(for: NSRange(location: location, length: 0))
        let linePrefixLength = max(0, location - lineRange.location)
        let linePrefix = nsText.substring(with: NSRange(location: lineRange.location, length: linePrefixLength))
        let trimmedPrefix = linePrefix.trimmingCharacters(in: .whitespaces)
        guard !trimmedPrefix.hasPrefix("//") else { return false }
        guard unescapedBacktickCount(in: linePrefix) % 2 == 0 else { return false }
        guard unescapedQuoteCount(in: linePrefix) % 2 == 0 else { return false }

        if location == lineRange.location {
            return true
        }

        let precedingRange = NSRange(location: lineRange.location, length: max(0, location - lineRange.location))
        let precedingText = nsText.substring(with: precedingRange)
        guard let previous = precedingText.reversed().first else { return true }
        return previous.isWhitespace
            || previous == "\n"
            || previous == "\r"
            || previous == "["
            || previous == "("
            || previous == "{"
    }

    private static func unescapedQuoteCount(in text: String) -> Int {
        unescapedCount(of: "\"", in: text)
    }

    private static func unescapedBacktickCount(in text: String) -> Int {
        unescapedCount(of: "`", in: text)
    }

    private static func unescapedCount(of target: Character, in text: String) -> Int {
        var count = 0
        var escaped = false
        for character in text {
            if escaped {
                escaped = false
                continue
            }
            if character == "\\" {
                escaped = true
                continue
            }
            if character == target {
                count += 1
            }
        }
        return count
    }

    private static func isCompletionCharacter(_ character: unichar) -> Bool {
        CharacterSet.alphanumerics.contains(UnicodeScalar(character) ?? "\0") || character == 95 || character == 45
    }

    /// The first diagnostic whose line(s) the caret currently sits on. The editor
    /// shows this one as a callout above the caret instead of an inline badge, so
    /// the badge never sits behind the caret. The text view suppresses the matching
    /// badge using the same caret-line test.
    private var cursorLineDiagnostic: TypstSourceDiagnostic? {
        // While the caret stays inside the paragraph it's editing, hold the
        // callout back — the line tint and underline still mark the error.
        if holdErrorPopupWhileEditing, activeEditParagraph != nil { return nil }
        let diagnostics = sourceDiagnostics[selectedPath] ?? []
        guard !diagnostics.isEmpty else { return nil }
        let ns = sourceText as NSString
        let caret = min(max(0, sourceCaretLocation), ns.length)
        let caretLine = ns.lineRange(for: NSRange(location: caret, length: 0))
        return diagnostics.first { diagnostic in
            guard diagnostic.range.location <= ns.length,
                  !diagnosticDismissals.contains(diagnostic) else { return false }
            let safe = NSRange(
                location: diagnostic.range.location,
                length: min(diagnostic.range.length, ns.length - diagnostic.range.location)
            )
            return NSIntersectionRange(caretLine, ns.lineRange(for: safe)).length > 0
        }
    }

    private func mergeDiagnostics(_ diagnostics: [TypstSourceDiagnostic]) {
        sourceDiagnostics = Dictionary(grouping: diagnostics, by: \.file)
    }

    private func compilerDiagnostics(from message: String) -> [TypstSourceDiagnostic] {
        TypstCompilerDiagnosticParser.parse(message, defaultFile: document.package.compileTargetPath).map { diagnostic in
            let normalizedFilePath = packagePath(forCompilerDiagnosticFile: diagnostic.file)
            guard let file = document.package.files.first(where: { $0.path == normalizedFilePath }) else {
                return diagnostic
            }
            return TypstSourceDiagnostic(
                file: normalizedFilePath,
                range: rangeForLineColumn(lineIndex: diagnostic.range.location, columnIndex: diagnostic.range.length, in: String(decoding: file.data, as: UTF8.self)),
                severity: diagnostic.severity,
                message: diagnostic.message
            )
        }
    }

    private func packagePath(forCompilerDiagnosticFile file: String) -> String {
        if document.package.files.contains(where: { $0.path == file }) {
            return file
        }

        if let suffixMatch = document.package.files.first(where: { file.hasSuffix("/" + $0.path) }) {
            return suffixMatch.path
        }

        let matchingBasenames = document.package.files.filter { $0.name == URL(fileURLWithPath: file).lastPathComponent }
        if matchingBasenames.count == 1, let match = matchingBasenames.first {
            return match.path
        }

        return file
    }

    private func rangeForLineColumn(lineIndex: Int, columnIndex: Int, in text: String) -> NSRange {
        let nsText = text as NSString
        var currentLine = 0
        var result = NSRange(location: 0, length: min(1, nsText.length))
        nsText.enumerateSubstrings(
            in: NSRange(location: 0, length: nsText.length),
            options: [.byLines, .substringNotRequired]
        ) { _, lineRange, _, stop in
            if currentLine == lineIndex {
                result = NSRange(location: min(lineRange.location + columnIndex, NSMaxRange(lineRange)), length: 1)
                stop.pointee = true
            }
            currentLine += 1
        }
        return result
    }

    /// Moves the caret to the source behind a spot the user clicked in the
    /// preview. Only opens the file when it isn't the one already in the
    /// editor: `select` resets a file to its top through the post-layout
    /// restore path, which would land after — and undo — a caret placed
    /// through the live `selectedRange` binding. The target travels through
    /// the same reveal path the Find sidebar uses, so it also survives the
    /// editor mounting fresh when the layout leaves preview-only mode.
    private func seek(to range: SourceRange) {
        let target = NSRange(location: range.start, length: max(0, range.end - range.start))
        if selectedView == .preview {
            selectedView = .source
        }
        if selectedPath != range.path {
            select(range.path, revealing: target)
        } else {
            requestEditorReveal(clampedRange(target, in: sourceText))
        }
        focusSourceEditor()
    }

    private func exportPDF() {
        let runID = beginExportRun()
        let package = packageSnapshotForExport()
        let renderer = self.renderer
        Task {
            do {
                #if os(iOS) || os(visionOS)
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "TypesetExports", directoryHint: .isDirectory)
                    .appending(path: UUID().uuidString, directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let outputURL = directory.appending(path: defaultPDFExportFilename())
                try await renderer.exportPDF(package: package, to: outputURL)
                await MainActor.run {
                    guard exportRunID == runID else { return }
                    pdfShareItem = PDFShareItem(url: outputURL)
                }
                #else
                let outputURL = FileManager.default.temporaryDirectory
                    .appending(path: "Typeset-\(UUID().uuidString).pdf")
                // Only a staging file: the save panel is handed the bytes.
                defer { try? FileManager.default.removeItem(at: outputURL) }
                try await renderer.exportPDF(package: package, to: outputURL)
                let data = try Data(contentsOf: outputURL)
                await MainActor.run {
                    guard exportRunID == runID else { return }
                    exportDocument = PDFExportDocument(data: data)
                    exportDefaultFilename = defaultPDFExportFilename()
                    isExportPresented = true
                }
                #endif
            } catch {
                await MainActor.run {
                    guard exportRunID == runID else { return }
                    recordLog(
                        "PDF export failed",
                        message: error.localizedDescription,
                        level: .error,
                        present: true
                    )
                }
            }
        }
    }

    private func printDocument() {
        let jobName = (defaultPDFExportFilename() as NSString).deletingPathExtension
        withExportedPDF(failureTitle: "Printing failed") { url in
            if !PDFPrinter.print(pdfAt: url, jobName: jobName) {
                recordLog(
                    "Printing failed",
                    message: "The document compiled, but the print panel could not be shown.",
                    level: .error,
                    present: true
                )
            }
        }
    }

    #if os(macOS)
    private func sharePDF() {
        withExportedPDF(failureTitle: "Sharing failed") { url in
            PDFSharing.present(url)
        }
    }
    #endif

    /// Compiles the document as it stands to a PDF in the temporary directory
    /// and hands over its URL. The file stays until the next launch clears
    /// `TypesetExports`: a print job or a share service reads it after this
    /// returns.
    private func withExportedPDF(failureTitle: LocalizedStringResource, perform: @escaping @MainActor (URL) -> Void) {
        let runID = beginExportRun()
        let package = packageSnapshotForExport()
        let renderer = self.renderer
        let filename = defaultPDFExportFilename()
        Task {
            do {
                let directory = FileManager.default.temporaryDirectory
                    .appending(path: "TypesetExports", directoryHint: .isDirectory)
                    .appending(path: UUID().uuidString, directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let outputURL = directory.appending(path: filename)
                try await renderer.exportPDF(package: package, to: outputURL)
                await MainActor.run {
                    guard exportRunID == runID else { return }
                    perform(outputURL)
                }
            } catch {
                await MainActor.run {
                    guard exportRunID == runID else { return }
                    recordLog(failureTitle, message: error.localizedDescription, level: .error, present: true)
                }
            }
        }
    }

    private func exportPDFToDefaultLocation() {
        guard canExportPDFToDefaultLocation else {
            recordLog(
                "PDF export failed",
                message: "Default-location PDF export requires a saved macOS document.",
                level: .error,
                present: true
            )
            return
        }

        guard let outputURL = defaultPDFExportURL else {
            recordLog(
                "PDF export failed",
                message: "Save the document before exporting to the default location.",
                level: .error,
                present: true
            )
            return
        }

        #if os(macOS)
        // The default location is the folder beside the document, which the
        // sandbox grant for the document itself does not cover.
        let exportFolder = outputURL.deletingLastPathComponent()
        guard FolderAccessStore.ensureAccess(
            to: exportFolder,
            requiresWrite: true,
            message: "Typeset saves “\(outputURL.lastPathComponent)” next to your document. Grant access to “\(exportFolder.lastPathComponent)” to export there."
        ) else {
            recordLog(
                "PDF export failed",
                message: "Typeset doesn't have permission to write into \(exportFolder.path).",
                level: .error,
                present: true
            )
            return
        }
        #endif

        exportPDFDirectly(to: outputURL, presentErrors: true)
    }

    #if os(macOS)
    /// Export on close never prompts, so the grant for the folder beside the
    /// document is requested while the document is still open: when it opens
    /// with the setting on, and when the setting is switched on.
    private func requestExportOnCloseFolderAccessIfNeeded(userInitiated: Bool) {
        guard autoExportPDFOnClose, canExportPDFToDefaultLocation,
              let outputURL = defaultPDFExportURL else { return }
        // Opening a bare .typ file already asks for this same folder.
        if !userInitiated, fileURL?.pathExtension.lowercased() == "typ" { return }

        let exportFolder = outputURL.deletingLastPathComponent()
        guard !FolderAccessStore.hasAccess(to: exportFolder, requiresWrite: true) else { return }

        // The open panel is modal; run it outside the view-update cycle.
        Task { @MainActor in
            // A folder turned down earlier this session is not asked for
            // again on every open; switching the setting on always asks.
            if userInitiated || !FolderAccessStore.wasDeclined(exportFolder),
               FolderAccessStore.ensureAccess(
                   to: exportFolder,
                   requiresWrite: true,
                   message: "Typeset saves “\(outputURL.lastPathComponent)” next to your document when it closes. Grant access to “\(exportFolder.lastPathComponent)” to export there."
               ) {
                return
            }
            recordLog(
                "PDF won't export on close",
                message: "Typeset doesn't have permission to write into \(exportFolder.path). Choose Export PDF to Default Location to grant access.",
                level: .warning
            )
        }
    }
    #endif

    /// Keeps the PDF beside the document current while it is edited: each
    /// successful compile of an edited document is written there, shortly
    /// after, so a burst of compiles writes once. The preview's PDF is the
    /// export's (the same compile), so nothing is compiled again. Like the
    /// export on close this never prompts, and a compile that fails leaves
    /// the last good PDF in place.
    private func scheduleLivePDFExport(_ data: Data) {
        livePDFExportTask?.cancel()
        livePDFExportTask = nil
        guard autoExportPDFOnClose, keepExportedPDFUpToDate, hasEditedSinceOpen,
              canExportPDFToDefaultLocation, data != lastLiveExportedPDF,
              let outputURL = defaultPDFExportURL else { return }

        #if os(macOS)
        let exportFolder = outputURL.deletingLastPathComponent()
        guard FolderAccessStore.hasAccess(to: exportFolder, requiresWrite: true) else { return }
        #endif

        livePDFExportTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            let failure = await Task.detached(priority: .utility) { () -> String? in
                let accessURL = outputURL.deletingLastPathComponent()
                let didAccess = accessURL.startAccessingSecurityScopedResource()
                defer {
                    if didAccess {
                        accessURL.stopAccessingSecurityScopedResource()
                    }
                }
                do {
                    // Atomic, so a viewer watching the file never reads half of it.
                    try data.write(to: outputURL, options: .atomic)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            if let failure {
                exportLogger.error("Live PDF export failed: \(failure, privacy: .private)")
            } else if !Task.isCancelled {
                lastLiveExportedPDF = data
            }
        }
    }

    private func cancelLivePDFExport() {
        livePDFExportTask?.cancel()
        livePDFExportTask = nil
    }

    private func exportPDFOnCloseIfNeeded() {
        guard canExportPDFToDefaultLocation, autoExportPDFOnClose, !didAutoExportPDFOnDisappear else { return }
        guard let outputURL = defaultPDFExportURL else { return }

        #if os(macOS)
        // Closing is no moment for a permission prompt; export only when a
        // stored grant already covers the destination folder.
        let exportFolder = outputURL.deletingLastPathComponent()
        guard FolderAccessStore.hasAccess(to: exportFolder, requiresWrite: true) else {
            exportLogger.info("PDF export on close skipped: no folder permission for \(exportFolder.path, privacy: .private)")
            return
        }
        #endif

        didAutoExportPDFOnDisappear = true
        let package = packageSnapshotForExport()
        let renderer = self.renderer
        Task {
            do {
                let accessURL = outputURL.deletingLastPathComponent()
                let didAccess = accessURL.startAccessingSecurityScopedResource()
                defer {
                    if didAccess {
                        accessURL.stopAccessingSecurityScopedResource()
                    }
                }

                try await renderer.exportPDF(package: package, to: outputURL)
            } catch {
                exportLogger.error("PDF export on close failed: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private func exportPDFDirectly(to outputURL: URL, presentErrors: Bool) {
        let runID = beginExportRun()
        let package = packageSnapshotForExport()
        let renderer = self.renderer
        Task {
            do {
                let accessURL = outputURL.deletingLastPathComponent()
                let didAccess = accessURL.startAccessingSecurityScopedResource()
                defer {
                    if didAccess {
                        accessURL.stopAccessingSecurityScopedResource()
                    }
                }

                try await renderer.exportPDF(package: package, to: outputURL)
                await MainActor.run {
                    guard exportRunID == runID else { return }
                    recordLog(
                        "PDF exported",
                        message: outputURL.path,
                        level: .info
                    )
                }
            } catch {
                await MainActor.run {
                    guard exportRunID == runID else { return }
                    recordLog(
                        "PDF export failed",
                        message: error.localizedDescription,
                        level: .error,
                        present: presentErrors
                    )
                }
            }
        }
    }

    private func packageSnapshotForExport() -> DocumentPackage {
        var package = document.package
        if selectedFile?.isTextEditable == true {
            try? package.updateSelectedText(sourceText)
        }
        return packageForCompile(package)
    }

    /// The package as the compiler should read it. A saved `.typeset` bundle
    /// is compiled in place like a folder: its unchanged files are exactly
    /// what the document system loaded (and reuses, untouched, on save), and
    /// the compile overlay carries every file this session changed. A folder
    /// load sets the root itself; an unsaved document has none and is
    /// mirrored instead.
    private func packageForCompile(_ package: DocumentPackage) -> DocumentPackage {
        var package = package
        if package.onDiskRootURL == nil, let fileURL,
           fileURL.pathExtension.lowercased() == "typeset" {
            package.onDiskRootURL = fileURL.standardizedFileURL
        }
        return package
    }

    private func prepareNewFolder() {
        let parent = folderCreationParent
        for attempt in 1...999 {
            let name = attempt == 1 ? "Untitled Folder" : "Untitled Folder \(attempt)"
            do {
                let path = try document.package.createFolder(named: name, in: parent)
                expandFolderIfNeeded(parent)
                selectedFolderPath = path
                pendingFileTreeEdit = .folder(path)
                setFileSidebarPresented(true)
                syncLanguageServiceWorkspace()
                return
            } catch TypesetPackageError.folderAlreadyExists(_) {
                continue
            } catch {
                recordLog("Folder creation failed", message: error.localizedDescription, level: .error, present: true)
                return
            }
        }

        recordLog("Folder creation failed", message: "Could not find an available folder name.", level: .error, present: true)
    }

    private func prepareNewFile() {
        let parent = folderCreationParent
        do {
            let path = try document.package.addFile(
                named: "Untitled.typ",
                data: Data(),
                in: parent
            )
            expandFolderIfNeeded(parent)
            select(path)
            pendingFileTreeEdit = .file(path)
            setFileSidebarPresented(true)
            syncLanguageServiceWorkspace()
            refreshPreview()
        } catch {
            recordLog("File creation failed", message: error.localizedDescription, level: .error, present: true)
        }
    }

    private func expandFolderIfNeeded(_ path: String?) {
        guard let path, !path.isEmpty else { return }
        var expandedFolders = Set(document.package.state.expandedFolders)
        expandedFolders.insert(path)
        document.package.updateExpandedFolders(Array(expandedFolders))
    }

    private func moveFile(_ path: String, toFolder folder: String?) {
        do {
            _ = try document.package.moveFile(
                at: path,
                toFolder: folder,
                updatingReferences: updateReferencesOnRename
            )
            refreshSelectedSourceFromPackage()
            syncLanguageServiceWorkspace()
            refreshPreview()
        } catch {
            recordLog("Move failed", message: error.localizedDescription, level: .error, present: true)
        }
    }

    private func moveFolder(_ path: String, toFolder folder: String?) {
        do {
            let movedPath = try document.package.moveFolder(
                at: path,
                toFolder: folder,
                updatingReferences: updateReferencesOnRename
            )
            if let selectedFolderPath {
                self.selectedFolderPath = Self.pathByReplacingPrefix(
                    selectedFolderPath,
                    sourcePrefix: path,
                    destinationPrefix: movedPath
                )
            }
            refreshSelectedSourceFromPackage()
            syncLanguageServiceWorkspace()
            refreshPreview()
        } catch {
            recordLog("Move failed", message: error.localizedDescription, level: .error, present: true)
        }
    }

    private func importExternalFiles(_ urls: [URL], toFolder folder: String?, copyOriginals: Bool) {
        guard !urls.isEmpty else { return }

        Task { @MainActor in
            var didImport = false

            for url in urls {
                do {
                    let didAccess = url.startAccessingSecurityScopedResource()
                    defer {
                        if didAccess {
                            url.stopAccessingSecurityScopedResource()
                        }
                    }

                    let data = try await Self.readImportedFile(at: url)
                    _ = try document.package.addFile(
                        named: url.lastPathComponent,
                        data: data,
                        in: folder
                    )
                    didImport = true

                    if !copyOriginals {
                        try? FileManager.default.removeItem(at: url)
                    }
                } catch {
                    recordLog("Import failed", message: "\(url.lastPathComponent): \(error.localizedDescription)", level: .error, present: true)
                }
            }

            if didImport {
                syncLanguageServiceWorkspace()
                refreshPreview()
            }
        }
    }

    /// Imports photos chosen from the system Photos library into the package.
    /// Library assets are frequently HEIC/HEIF, which Typst cannot render, so
    /// anything that isn't already a Typst-friendly format is transcoded to PNG
    /// before it lands in the package. New files go into the currently selected
    /// folder (matching the file importer), and `addFile` de-duplicates names.
    private func importPhotos(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        let folder = folderCreationParent

        Task { @MainActor in
            var didImport = false

            for (index, item) in items.enumerated() {
                do {
                    guard let rawData = try await item.loadTransferable(type: Data.self) else {
                        recordLog("Photo import failed", message: "Could not load the selected photo.", level: .error, present: true)
                        continue
                    }

                    guard let normalized = Self.typstFriendlyImageData(rawData, contentType: item.supportedContentTypes.first) else {
                        recordLog("Photo import failed", message: "The selected photo is in an unsupported format.", level: .error, present: true)
                        continue
                    }

                    let baseName = items.count > 1 ? "Photo \(index + 1)" : "Photo"
                    _ = try document.package.addFile(
                        named: "\(baseName).\(normalized.ext)",
                        data: normalized.data,
                        in: folder
                    )
                    didImport = true
                } catch {
                    recordLog("Photo import failed", message: error.localizedDescription, level: .error, present: true)
                }
            }

            if didImport {
                syncLanguageServiceWorkspace()
                refreshPreview()
            }
        }
    }

    /// Returns image data in a format Typst can render. PNG/JPEG/GIF/SVG pass
    /// through unchanged; everything else (HEIC/HEIF/TIFF/RAW/…) is decoded and
    /// re-encoded as JPEG — the right choice for the photographic content these
    /// formats hold (far smaller than PNG, and these sources have no alpha to
    /// preserve). Returns `nil` only if the data can't be decoded as an image.
    private static func typstFriendlyImageData(_ data: Data, contentType: UTType?) -> (data: Data, ext: String)? {
        if let contentType {
            if contentType.conforms(to: .png) { return (data, "png") }
            if contentType.conforms(to: .jpeg) { return (data, "jpg") }
            if contentType.conforms(to: .gif) { return (data, "gif") }
            if contentType.conforms(to: .svg) { return (data, "svg") }
        }

        #if os(macOS)
        guard let rep = NSBitmapImageRep(data: data),
              let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9]) else { return nil }
        return (jpeg, "jpg")
        #else
        guard let image = UIImage(data: data), let jpeg = image.jpegData(compressionQuality: 0.9) else { return nil }
        return (jpeg, "jpg")
        #endif
    }

    /// Reads a file being imported off the main actor and under file
    /// coordination: it can be large, or a cloud file that has to download
    /// first, and either would otherwise stall the window for the duration.
    nonisolated private static func readImportedFile(at url: URL) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            var coordinationError: NSError?
            var result: Result<Data, Error> = .failure(CocoaError(.fileReadUnknown))
            NSFileCoordinator(filePresenter: nil).coordinate(
                readingItemAt: url,
                options: [],
                error: &coordinationError
            ) { readableURL in
                result = Result { try Data(contentsOf: readableURL) }
            }
            if let coordinationError { throw coordinationError }
            return try result.get()
        }.value
    }

    @MainActor
    private func importExternalFileForSourceDrop(_ url: URL) -> String? {
        do {
            if let packagePath = packagePath(forFileURL: url),
               document.package.files.contains(where: { $0.path == packagePath }) {
                return packagePath
            }

            let didAccess = url.startAccessingSecurityScopedResource()
            defer {
                if didAccess {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            let data = try Data(contentsOf: url)
            let importedPath = try document.package.addFile(
                named: url.lastPathComponent,
                data: data,
                in: nil
            )
            syncLanguageServiceWorkspace()
            refreshPreview()
            return importedPath
        } catch {
            recordLog("Import failed", message: "\(url.lastPathComponent): \(error.localizedDescription)", level: .error, present: true)
            return nil
        }
    }

    @MainActor
    private func importPastedImageForSourcePaste(data: Data, suggestedName: String) -> String? {
        do {
            let importedPath = try document.package.addFile(
                named: suggestedName,
                data: data,
                in: nil
            )
            syncLanguageServiceWorkspace()
            refreshPreview()
            return importedPath
        } catch {
            recordLog("Paste failed", message: "\(suggestedName): \(error.localizedDescription)", level: .error, present: true)
            return nil
        }
    }

    private func renameFile(_ path: String, to name: String) {
        do {
            _ = try document.package.renameFile(
                at: path,
                to: name,
                updatingReferences: updateReferencesOnRename
            )
            refreshSelectedSourceFromPackage()
            syncLanguageServiceWorkspace()
            refreshPreview()
        } catch {
            recordLog("Rename failed", message: error.localizedDescription, level: .error, present: true)
        }
    }

    private func renameFolder(_ path: String, to name: String) {
        do {
            let renamedPath = try document.package.renameFolder(
                at: path,
                to: name,
                updatingReferences: updateReferencesOnRename
            )
            if let selectedFolderPath {
                self.selectedFolderPath = Self.pathByReplacingPrefix(
                    selectedFolderPath,
                    sourcePrefix: path,
                    destinationPrefix: renamedPath
                )
            }
            refreshSelectedSourceFromPackage()
            syncLanguageServiceWorkspace()
            refreshPreview()
        } catch {
            recordLog("Rename failed", message: error.localizedDescription, level: .error, present: true)
        }
    }

    private func refreshSelectedSourceFromPackage() {
        selectedPath = document.package.selectedPath
        sourceText = document.package.text(for: selectedPath)
    }

    private func reconcileViewStateWithPackage() {
        let packageSelectedPath = document.package.files.contains(where: { $0.path == selectedPath })
            ? selectedPath
            : document.package.selectedPath
        var didReconcile = false

        if selectedPath != packageSelectedPath {
            selectedPath = packageSelectedPath
            selectedRange = nil
            didReconcile = true
        }

        let packageText = document.package.text(for: packageSelectedPath)
        if sourceText != packageText {
            sourceText = packageText
            didReconcile = true
        }

        guard didReconcile else { return }
        clearCompletions()
        hoverInfo = nil
        signatureHelp = nil
        dismissedHelpSubjects = []
        activeEditParagraph = nil
        syncLanguageServiceWorkspace()
        refreshPreview()
    }

    private func deleteFile(_ path: String) {
        do {
            try document.package.deleteFile(at: path)
            if selectedPath == path {
                selectedPath = ""
                sourceText = ""
                selectedRange = nil
                select(document.package.selectedPath, restoringEditorState: true)
            }
            syncLanguageServiceWorkspace()
            refreshPreview()
        } catch {
            recordLog("Delete failed", message: error.localizedDescription, level: .error, present: true)
        }
    }

    private func duplicateFile(_ path: String) {
        guard let original = document.package.files.first(where: { $0.path == path }) else { return }
        let components = path.split(separator: "/").map(String.init)
        let folder = components.count > 1 ? components.dropLast().joined(separator: "/") : nil
        let fileName = components.last ?? path
        let base: String
        let ext: String
        if let dot = fileName.lastIndex(of: "."), dot != fileName.startIndex {
            base = String(fileName[..<dot])
            ext = String(fileName[dot...])
        } else {
            base = fileName
            ext = ""
        }
        do {
            // `addFile` de-duplicates, so a second copy becomes "… copy 2".
            let newPath = try document.package.addFile(
                named: "\(base) copy\(ext)",
                data: original.data,
                in: folder
            )
            // Only switch the editor to the copy when it's text-editable. A
            // duplicated PDF/image isn't an editor target — selecting it would
            // swap the editor for an asset preview and decode binary as UTF-8.
            if document.package.files.first(where: { $0.path == newPath })?.isTextEditable == true {
                select(newPath)
            }
            syncLanguageServiceWorkspace()
            refreshPreview()
        } catch {
            recordLog("Duplicate failed", message: error.localizedDescription, level: .error, present: true)
        }
    }

    private func deleteFolder(_ path: String) {
        do {
            try document.package.deleteFolder(at: path)
            if selectedFolderPath == path || selectedFolderPath?.hasPrefix(path + "/") == true {
                selectedFolderPath = nil
            }
            if selectedPath != document.package.selectedPath {
                selectedPath = ""
                sourceText = ""
                selectedRange = nil
                select(document.package.selectedPath, restoringEditorState: true)
            }
            syncLanguageServiceWorkspace()
            refreshPreview()
        } catch {
            recordLog("Delete failed", message: error.localizedDescription, level: .error, present: true)
        }
    }

    private func setCompileTarget(_ path: String) {
        guard canSetCompileTarget else { return }
        do {
            try document.package.setCompileTarget(path: path)
            syncLanguageServiceWorkspace()
            refreshPreview()
        } catch {
            recordLog("Target selection failed", message: error.localizedDescription, level: .error, present: true)
        }
    }

    private static func isImageFile(path: String) -> Bool {
        let fileExtension = URL(fileURLWithPath: path).pathExtension
        guard !fileExtension.isEmpty,
              let type = UTType(filenameExtension: fileExtension) else {
            return false
        }

        return type.conforms(to: .image)
    }

    private static func pathByReplacingPrefix(_ path: String, sourcePrefix: String, destinationPrefix: String) -> String {
        if path == sourcePrefix {
            return destinationPrefix
        }
        if path.hasPrefix(sourcePrefix + "/") {
            let suffix = path.dropFirst(sourcePrefix.count + 1)
            return destinationPrefix.isEmpty ? String(suffix) : "\(destinationPrefix)/\(suffix)"
        }
        return path
    }

    private func clampedRange(_ range: NSRange, in text: String) -> NSRange {
        let length = (text as NSString).length
        let location = min(max(0, range.location), length)
        return NSRange(location: location, length: min(max(0, range.length), max(0, length - location)))
    }

    private func defaultPDFExportFilename() -> String {
        let mainPath = document.package.mainTypstPath ?? document.package.compileTargetPath
        let baseName = URL(fileURLWithPath: mainPath)
            .deletingPathExtension()
            .lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(baseName.isEmpty ? "Typeset Export" : baseName).pdf"
    }

    private var defaultPDFExportURL: URL? {
        guard let documentURL = fileURL ?? loadedTypstDirectoryFileURL else { return nil }
        return documentURL
            .deletingLastPathComponent()
            .appending(path: defaultPDFExportFilename())
            .standardizedFileURL
    }

    private var supportsPDFExport: Bool {
        #if os(macOS) || os(iOS) || os(visionOS)
        true
        #else
        false
        #endif
    }

    private var canExportPDFToDefaultLocation: Bool {
        #if os(macOS)
        supportsPDFExport && defaultPDFExportURL != nil
        #else
        false
        #endif
    }

    private func beginDiagnosticRun() -> UUID {
        let runID = UUID()
        diagnosticRunID = runID
        logEntries.removeAll()
        return runID
    }

    private func beginExportRun() -> UUID {
        let runID = UUID()
        exportRunID = runID
        return runID
    }

    /// Names this document's language-workspace mirror. A digest of the path
    /// rather than `hashValue`, which is seeded per launch: every launch gave
    /// every document a new mirror directory and left the old one behind.
    private var languageServiceDocumentID: String {
        guard let fileURL else { return untitledLanguageDocumentID }
        let digest = SHA256.hash(data: Data(fileURL.standardizedFileURL.path.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// With a `runID` this is a compile's result: it replaces the compile log,
    /// unless a newer compile has started. Without one it is a notice, which
    /// compiles leave alone (see `noticeEntries`); `present` then opens the
    /// log, once per distinct message.
    /// `title` is a localisable resource so that every literal passed here
    /// lands in the String Catalog; `message` is usually an error's own text.
    private func recordLog(_ title: LocalizedStringResource, message: String, level: DiagnosticLogEntry.Level, runID: UUID? = nil, present: Bool = false) {
        let title = String(localized: title)
        let entry = DiagnosticLogEntry(title: title, message: message, level: level)
        if let runID {
            guard diagnosticRunID == runID else { return }
            logEntries = [entry]
            return
        }
        // The same message again replaces its earlier copy; different ones
        // (two files failing to import) stand side by side.
        noticeEntries.removeAll { $0.title == title && $0.message == message }
        noticeEntries.append(entry)
        if noticeEntries.count > Self.noticeEntryLimit {
            noticeEntries.removeFirst(noticeEntries.count - Self.noticeEntryLimit)
        }
        if present, !isLogPresented, presentedNoticeKeys.insert("\(title)\n\(message)").inserted {
            presentLogs()
        }
    }

    private static let noticeEntryLimit = 50

    /// `present` is deliberately not acted on here: these arrive with every
    /// compile of a document that has an error in it, and opening the log
    /// over the editor while the user types would be worse than the toolbar's
    /// error badge.
    private func recordDiagnostics(_ diagnostics: [TypstSourceDiagnostic], runID: UUID? = nil, present: Bool = false) {
        if let runID, diagnosticRunID != runID {
            return
        }
        logEntries = diagnostics.map { diagnostic in
            DiagnosticLogEntry(
                title: diagnosticTitle(for: diagnostic),
                message: diagnostic.message,
                level: diagnostic.severity == .error ? .error : .warning,
                diagnostic: diagnostic
            )
        }
    }

    private func diagnosticTitle(for diagnostic: TypstSourceDiagnostic) -> String {
        let line = lineNumber(for: diagnostic.range, in: document.package.text(for: diagnostic.file))
        return "\(diagnostic.file):\(line)"
    }

    private func lineNumber(for range: NSRange, in text: String) -> Int {
        let nsText = text as NSString
        let location = min(max(0, range.location), nsText.length)
        let prefix = nsText.substring(to: location)
        return prefix.filter { $0 == "\n" }.count + 1
    }

    private var folderCreationParent: String? {
        if let selectedFolderPath {
            return selectedFolderPath
        }

        let parts = selectedPath.split(separator: "/").map(String.init)
        guard parts.count > 1 else { return nil }
        return parts.dropLast().joined(separator: "/")
    }

    private var packageRootURL: URL? {
        guard let fileURL else { return nil }
        if fileURL.pathExtension.lowercased() == "typ" {
            return fileURL.deletingLastPathComponent().standardizedFileURL
        }
        return fileURL.standardizedFileURL
    }

    /// The on-disk folder we mirror to, or `nil` when not in directory mode
    /// (a `.typeset` package persists through the document's file wrapper instead).
    private var directoryModeRootURL: URL? {
        loadedTypstDirectoryFileURL != nil ? packageRootURL : nil
    }

    /// The package path of the opened `.typ` — the file the SwiftUI document
    /// (DocumentGroup) persists itself and whose modification date
    /// it tracks. Our directory write-through and watcher leave it ENTIRELY to
    /// the document machinery: writing it ourselves desyncs that tracking and
    /// triggers a spurious "the file has been changed by another application" on
    /// the next save.
    private var documentManagedPath: String? {
        guard loadedTypstDirectoryFileURL != nil else { return nil }
        return loadedTypstDirectoryFileURL.flatMap { packagePath(forFileURL: $0) }
    }

    /// Records the package's current files/folders as the on-disk baseline
    /// without writing anything — used right after loading a folder, since the
    /// package already matches disk at that point. The document-managed file is
    /// excluded so our subsystem never tracks (and thus never deletes/rewrites) it.
    private func resetDiskSnapshotFromPackage() {
        let managed = documentManagedPath
        diskFileSnapshot = Dictionary(
            document.package.files.filter { $0.path != managed }.map { ($0.path, $0.data.hashValue) },
            uniquingKeysWith: { first, _ in first }
        )
        diskFolderSnapshot = Set(document.package.allFolderPaths)
        writeThroughCreatedPaths = []
        diskMirrorGeneration += 1
        // The freshly loaded package matches disk, so the opened file's bytes are
        // the agreed baseline for its external-change detection.
        managedFileDiskHash = managed.flatMap { path in
            document.package.files.first { $0.path == path }?.data.hashValue
        }
    }

    private func scheduleDirectorySync() {
        guard directoryModeRootURL != nil else { return }
        directorySyncTask?.cancel()
        directorySyncTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            syncDirectoryToDisk()
        }
    }

    /// Mirrors the in-memory package back to the real folder: writes new and
    /// changed files, creates new folders, and removes files/folders that were
    /// previously ours but have since been deleted/renamed/moved out of the
    /// package. Removals are scoped to the snapshot, so a file that exists on
    /// disk but was never part of the package is never touched — and within
    /// the snapshot, to what this session meant to remove (see
    /// `DocumentPackage.mirrorRemovalPlan`).
    private func syncDirectoryToDisk(root explicitRoot: URL? = nil) {
        directorySyncTask?.cancel()
        directorySyncTask = nil
        guard let root = explicitRoot ?? directoryModeRootURL else { return }
        // Every package we install in directory mode comes from the folder
        // loader. One without a root is the document system's own read of the
        // lone .typ: it says nothing about the folder, so mirroring it would
        // remove every sibling. It is re-adopted instead; keep the snapshot.
        guard document.package.onDiskRootURL != nil else { return }
        // Whether this pass touched the folder at all; see the end.
        var didTouchDisk = false
        let fileManager = FileManager.default
        let currentFolders = Set(document.package.allFolderPaths)

        // 0. A rename that only changes case. On a case-insensitive volume
        // (the macOS default) the old and new spellings name ONE item, so the
        // usual "write the new path, trash the old" would trash the file just
        // written. Rename it in place and treat the old spelling as done.
        var baseline = diskFileSnapshot
        let respelled = renameCaseOnlyChangesOnDisk(root: root, currentFolders: currentFolders)
        for (old, new) in respelled {
            didTouchDisk = true
            if let hash = baseline.removeValue(forKey: old) { baseline[new] = hash }
            if writeThroughCreatedPaths.remove(old) != nil { writeThroughCreatedPaths.insert(new) }
        }

        // 1. Create newly added folders, shallowest first.
        for folder in currentFolders.subtracting(diskFolderSnapshot)
            .sorted(by: { $0.count < $1.count }) {
            let url = root.appending(path: folder)
            let existed = fileManager.fileExists(atPath: url.path)
            try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            if !existed {
                writeThroughCreatedPaths.insert(folder)
                didTouchDisk = true
            }
        }

        // 2. Write new and changed files.
        // A file under an unresolved conflict is frozen on disk until the user
        // decides — never let the write-through clobber the external version.
        let conflictPath = pendingConflict?.path
        let managed = documentManagedPath
        var nextSnapshot: [String: Int] = [:]
        for file in document.package.files {
            // The opened .typ is persisted by the document machinery; leave it
            // out of our writes AND our snapshot entirely.
            if file.path == managed { continue }
            let hash = file.data.hashValue
            if file.path == conflictPath {
                nextSnapshot[file.path] = baseline[file.path] ?? hash
                continue
            }
            guard baseline[file.path] != hash else {
                nextSnapshot[file.path] = hash
                continue
            }
            // Never write emptiness over a file that had content when it was
            // loaded and was not deliberately edited — that combination is the
            // signature of an incomplete read, not of user intent.
            if file.data.isEmpty,
               !document.package.changedPaths.contains(file.path),
               document.package.loadedByteCounts[file.path, default: 0] > 0 {
                recordLog(
                    "Write skipped",
                    message: "\(file.path) is unexpectedly empty in memory; its on-disk content was left untouched.",
                    level: .warning
                )
                nextSnapshot[file.path] = baseline[file.path] ?? hash
                continue
            }
            let url = root.appending(path: file.path)
            try? fileManager.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let isNewOnDisk = baseline[file.path] == nil && !fileManager.fileExists(atPath: url.path)
            didTouchDisk = true
            do {
                try file.data.write(to: url, options: .atomic)
                // Only a write that landed becomes the baseline.
                nextSnapshot[file.path] = hash
                if isNewOnDisk { writeThroughCreatedPaths.insert(file.path) }
            } catch {
                // Disk still holds what it held, so the baseline must too: the
                // next sync then sees the file as unwritten and tries again,
                // and a folder re-read finds disk == baseline rather than an
                // "external change" to load over the user's edits. A file with
                // no baseline stays out, as any not-yet-written file does.
                if let previous = baseline[file.path] { nextSnapshot[file.path] = previous }
                recordLog("Save failed", message: "\(file.path): \(error.localizedDescription)", level: .error, present: true)
            }
        }

        // 3. Remove the files, then the folders (deepest first), that this
        // session took out of the package. Being gone from the package is not
        // enough: an undo can restore a package that predates files another
        // program has added since, and those must survive it.
        var removals = document.package.mirrorRemovalPlan(
            mirroredFiles: Set(diskFileSnapshot.keys),
            mirroredFolders: diskFolderSnapshot,
            createdByMirror: writeThroughCreatedPaths
        )
        // An old spelling is not a second item to take away (see step 0).
        removals.files.removeAll { respelled[$0] != nil }
        removals.folders.removeAll { respelled[$0] != nil }
        removals.retained.removeAll { respelled[$0] != nil }
        for removed in removals.files + removals.folders {
            didTouchDisk = true
            removeManagedItemGently(at: root.appending(path: removed))
            writeThroughCreatedPaths.remove(removed)
        }

        // A folder re-read that started before this pass describes a disk, or
        // is about to be compared with a baseline, that no longer holds; it
        // must not be applied (see `diskMirrorGeneration`). A pass that
        // changed neither — nearly all of them: typing in the opened file
        // schedules one per pause, and that file isn't ours to write — leaves
        // a running re-read valid.
        if didTouchDisk || nextSnapshot != diskFileSnapshot || currentFolders != diskFolderSnapshot {
            diskMirrorGeneration += 1
        }
        diskFileSnapshot = nextSnapshot
        diskFolderSnapshot = currentFolders

        // Retained items are no longer in the snapshot, so the next re-read
        // sees them as new on disk and folds them back into the package.
        if !removals.retained.isEmpty {
            let listed = removals.retained.prefix(5).joined(separator: ", ")
            let more = removals.retained.count > 5 ? " and \(removals.retained.count - 5) more" : ""
            recordLog(
                "Removal skipped",
                message: "\(listed)\(more) left the in-memory package without being deleted here; the folder on disk was left untouched.",
                level: .warning
            )
            if explicitRoot == nil { scheduleExternalReconcile() }
        }
    }

    /// The snapshot paths the package now spells with different case where both
    /// spellings name one item on disk — a case-only rename on a
    /// case-insensitive volume — keyed old to new, after renaming each on disk.
    /// Folders go first, shallowest first, so a renamed folder's files are
    /// already under the new spelling when their turn comes. On a
    /// case-sensitive volume the two spellings are different items (or the new
    /// one doesn't exist yet), nothing matches, and the ordinary write and
    /// removal apply.
    private func renameCaseOnlyChangesOnDisk(root: URL, currentFolders: Set<String>) -> [String: String] {
        let currentFiles = Set(document.package.files.map(\.path))
        var respelled: [String: String] = [:]

        func adopt(missing: [String], current: Set<String>) {
            guard !missing.isEmpty else { return }
            let currentByFoldedPath = Dictionary(
                current.map { ($0.lowercased(), $0) },
                uniquingKeysWith: { first, _ in first }
            )
            for old in missing {
                guard let new = currentByFoldedPath[old.lowercased()], new != old else { continue }
                let oldURL = root.appending(path: old)
                let newURL = root.appending(path: new)
                guard Self.isSameItemOnDisk(oldURL, newURL) else { continue }
                // rename(2), not FileManager: it is the call documented to
                // respell an entry whose source and destination are one file.
                // A failure leaves the old spelling on disk, which still must
                // not be trashed — it IS the file.
                _ = Darwin.rename(oldURL.path, newURL.path)
                respelled[old] = new
            }
        }

        adopt(
            missing: diskFolderSnapshot.subtracting(currentFolders).sorted { $0.count < $1.count },
            current: currentFolders
        )
        adopt(
            missing: Set(diskFileSnapshot.keys).subtracting(currentFiles).sorted(),
            current: currentFiles
        )
        return respelled
    }

    private static func isSameItemOnDisk(_ first: URL, _ second: URL) -> Bool {
        guard let firstID = try? first.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier,
              let secondID = try? second.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        else { return false }
        return firstID.isEqual(secondID)
    }

    /// Removes an item the write-through previously managed, preferring the
    /// Trash so an unexpected removal stays recoverable. On a volume with no
    /// Trash the item is left in place — an orphaned file can be cleaned up,
    /// a deleted one is gone.
    private func removeManagedItemGently(at url: URL) {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return }
        // The loader leaves directories such as `.git` out of the package, so
        // a folder the package no longer has can still hold one on disk.
        // Trashing the folder would take it along; its tracked files are
        // already gone, so leave what remains where it is.
        if isDirectory.boolValue, Self.holdsUntrackedDirectory(url) {
            recordLog(
                "Folder left in place",
                message: "\(url.lastPathComponent) still holds a folder Typeset does not manage, so it was not moved to the Trash.",
                level: .warning
            )
            return
        }
        do {
            try fileManager.trashItem(at: url, resultingItemURL: nil)
        } catch {
            recordLog(
                "Removed file left in place",
                message: "\(url.lastPathComponent) could not be moved to the Trash: \(error.localizedDescription)",
                level: .warning
            )
        }
    }

    private static func holdsUntrackedDirectory(_ url: URL) -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return false }
        for case let child as URL in enumerator {
            if DocumentPackage.isSkippedDirectoryName(child.lastPathComponent),
               (try? child.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                return true
            }
        }
        return false
    }

    // MARK: - External folder monitoring (#1 reflect changes, #3 conflict prompt)

    #if os(macOS)
    /// (Re)starts the folder watcher for the current directory-mode root. Safe to
    /// call repeatedly; tears down any previous watcher first.
    private func startDirectoryWatcher() {
        stopDirectoryWatcher()
        guard let root = directoryModeRootURL else { return }
        directoryWatcher = DirectoryWatcher(rootURL: root) {
            // FSEvents callback runs on a background queue; hop to the main actor.
            Task { @MainActor in
                scheduleExternalReconcile()
            }
        }
    }

    private func stopDirectoryWatcher() {
        directoryWatcher?.stop()
        directoryWatcher = nil
        externalReconcileTask?.cancel()
        externalReconcileTask = nil
    }
    #endif

    private func scheduleExternalReconcile() {
        guard directoryModeRootURL != nil else { return }
        externalReconcileTask?.cancel()
        externalReconcileTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            reconcileExternalChanges()
        }
    }

    /// True when the open (selected) text file has unsaved edits relative to what
    /// we last wrote/loaded to disk. A file with no snapshot baseline is one the
    /// app just created and hasn't synced yet — treat it as unsaved so it is
    /// never silently dropped.
    private func openFileHasUnsavedEdits(_ path: String) -> Bool {
        guard selectedFile?.isTextEditable == true else { return false }
        guard let snapshotHash = diskFileSnapshot[path] else { return true }
        return Data(sourceText.utf8).hashValue != snapshotHash
    }

    /// Creates `folder` (and any missing ancestors) in `package` if absent.
    private func ensureFolderExists(_ folder: String, in package: inout DocumentPackage) {
        guard !package.allFolderPaths.contains(folder) else { return }
        var prefix = ""
        for part in folder.split(separator: "/").map(String.init) {
            let path = prefix.isEmpty ? part : "\(prefix)/\(part)"
            if !package.allFolderPaths.contains(path) {
                _ = try? package.createFolder(named: part, in: prefix.isEmpty ? nil : prefix)
            }
            prefix = path
        }
    }

    /// Re-reads the folder from disk and reconciles genuine external changes into
    /// the package/editor. Our own writes (write-through AND the SwiftUI document
    /// autosave of the open file) keep disk == the editor/snapshot, so they
    /// self-suppress; only true external changes are applied. The open file is
    /// special-cased: if it changed on disk while it has unsaved edits, we never
    /// clobber — we raise a conflict prompt instead.
    private func reconcileExternalChanges() {
        externalReconcileTask?.cancel()
        externalReconcileTask = nil
        #if os(macOS)
        // A late hop from an already-torn-down watcher must be a no-op.
        guard directoryWatcher != nil else { return }
        #endif
        // Don't reconcile while a conflict prompt is up; we re-run after it resolves.
        guard pendingConflict == nil else { return }
        // One read at a time; whatever prompted this request is picked up by
        // a fresh pass once the running one has been applied.
        guard !isExternalReconcileReading else {
            externalReconcileRequestedDuringRead = true
            return
        }
        // A replaced document that could not be re-adopted yet: retry that
        // rather than merging the folder into a package that isn't one.
        if readoptFolderIfDocumentWasReplaced(previous: nil) { return }
        guard let root = directoryModeRootURL, let openedURL = loadedTypstDirectoryFileURL else { return }

        // Read BEFORE the bytes below, so it is never newer than the version we
        // load: acknowledging it to the NSDocument can't hide a later write.
        let managedDiskDate = managedFileModificationDate(at: openedURL)

        // Re-read disk through the same loader so file filtering can't drift.
        // The loader reads every file in the folder under file coordination,
        // and this runs after every write of ours as well as every outside
        // one, so it stays off the main actor: on it, a large folder hitched
        // the editor at each typing pause.
        let generation = diskMirrorGeneration
        isExternalReconcileReading = true
        Task { @MainActor in
            let fresh = await Task.detached(priority: .userInitiated) {
                try? DocumentPackage(directoryURL: root, openedFileURL: openedURL)
            }.value
            isExternalReconcileReading = false
            let requestedDuringRead = externalReconcileRequestedDuringRead
            externalReconcileRequestedDuringRead = false

            // The folder was written, or the snapshot re-baselined, while the
            // read ran: what it saw may predate that, and applying it would
            // take our own write for an external change. Read again instead.
            guard generation == diskMirrorGeneration else {
                scheduleExternalReconcile()
                return
            }
            // A transient failure (root vanished, mid atomic-rename) just
            // bails; a later event retries.
            if let fresh {
                applyExternalReconcile(fresh, root: root, openedURL: openedURL, managedDiskDate: managedDiskDate)
            }
            if requestedDuringRead { scheduleExternalReconcile() }
        }
    }

    /// The main-actor half of `reconcileExternalChanges`: merges a folder
    /// re-read into the package and editor. Everything else it consults —
    /// editor text, package, snapshot — is read here, at apply time, so edits
    /// made while the read ran are part of the comparison.
    private func applyExternalReconcile(
        _ loaded: DocumentPackage,
        root: URL,
        openedURL: URL,
        managedDiskDate: Date?
    ) {
        // The world may have moved on during the read: the watcher torn down,
        // a prompt raised, another document's folder now current, or the
        // document system swapping in its own lone-file package.
        #if os(macOS)
        guard directoryWatcher != nil else { return }
        #endif
        guard pendingConflict == nil,
              directoryModeRootURL == root,
              loadedTypstDirectoryFileURL == openedURL else { return }
        if readoptFolderIfDocumentWasReplaced(previous: nil) { return }

        var fresh = loaded
        reportSkippedFiles(fresh.skippedFiles)
        startCloudDownloads(for: fresh)

        // The opened .typ is owned by the document machinery (it persists and
        // resolves conflicts for that file natively). Exclude it from our disk
        // diff/snapshot, and keep its in-app content in `fresh` so a
        // neighbor-triggered reconcile never reverts the user's edits to it.
        let managed = documentManagedPath
        // The opened document is normally left to SwiftUI, but SwiftUI has no
        // live "changed on disk" prompt, so monitor it here too. Capture its
        // on-disk bytes now, before the in-app copy below overwrites them in
        // `fresh`, and compare against the editor and the agreed baseline.
        // Read again here rather than taken from `fresh`: that was read off
        // the main actor a moment ago, and the document may have autosaved the
        // editor's text since. Comparing those older bytes with the editor's
        // current text would take the user's own save for an external change.
        let managedDiskText: String? = managed.flatMap { path in
            if let data = try? Data(contentsOf: openedURL) {
                return String(decoding: data, as: UTF8.self)
            }
            return fresh.files.contains(where: { $0.path == path }) ? fresh.text(for: path) : nil
        }
        let managedEditorText: String? = managed.map { path in
            path == selectedPath ? sourceText : document.package.text(for: path)
        }
        let managedDiskHash = managedDiskText.map { Data($0.utf8).hashValue }
        // A genuine external write: disk moved off the baseline AND differs from
        // the editor (our own saves echo back as disk == editor and are ignored).
        let managedChangedExternally = managed != nil
            && managedDiskHash != managedFileDiskHash
            && managedDiskText != managedEditorText
        // Unsaved edits = the editor has moved off that same baseline.
        let managedHasUnsavedEdits =
            managedEditorText.map { Data($0.utf8).hashValue } != managedFileDiskHash
        if let managed, let inApp = document.package.files.first(where: { $0.path == managed }),
           fresh.files.contains(where: { $0.path == managed }) {
            try? fresh.updateFileData(inApp.data, for: managed)
        }

        // Snapshot the ACTUAL disk state now, before merging any in-memory-only
        // files back into `fresh`. We re-baseline to THIS, so files that exist
        // only in memory are left out of the baseline and the write-through
        // actually persists them.
        let diskHashes = Dictionary(fresh.files.filter { $0.path != managed }.map { ($0.path, $0.data.hashValue) }, uniquingKeysWith: { first, _ in first })
        let diskFolders = Set(fresh.allFolderPaths)

        // Whenever the opened file's disk bytes and the editor agree (our own
        // save echoing back, or no change at all), advance its baseline now —
        // even if the guard below returns early — so a later edit is not misread
        // as an unsaved change against a stale baseline.
        if managed != nil, let managedDiskHash, managedDiskText == managedEditorText {
            managedFileDiskHash = managedDiskHash
            // Same bytes under a new date (a rewrite that changed nothing, or a
            // reload whose date was read a write too early): nothing to lose.
            acknowledgeManagedFileVersion(modifiedAt: managedDiskDate)
        }

        // Self-write echo / no genuine change. The opened file is tracked apart
        // from `diskHashes`, so check it explicitly too.
        guard diskHashes != diskFileSnapshot || diskFolders != diskFolderSnapshot
            || managedChangedExternally else { return }

        // Preserve in-app files created/imported but not yet written to disk
        // (absent from disk AND from the snapshot): merge them into `fresh` so
        // adopting it doesn't wipe freshly authored content. They're tracked as
        // `pendingWrites` and kept OUT of the disk baseline, so the next
        // write-through writes them.
        var pendingWrites: Set<String> = []
        // The same goes for a file that WAS on disk, has been edited here
        // since (its bytes differ from the baseline), and has now been removed
        // by another program before the write-through got to it: the edit is
        // the only copy left, so it is kept and written back.
        //
        // "Edited here" means the package recorded the change, not merely that
        // the bytes differ: a file that is unexpectedly empty in memory (an
        // incomplete read; see the write-through) differs too, and must not
        // be promoted into something to write.
        let editedHere = document.package.changedPaths
        for file in document.package.files
        where file.path != managed && diskHashes[file.path] == nil
            && (diskFileSnapshot[file.path] == nil
                || (diskFileSnapshot[file.path] != file.data.hashValue && editedHere.contains(file.path))) {
            let parts = file.path.split(separator: "/").map(String.init)
            let folder = parts.count > 1 ? parts.dropLast().joined(separator: "/") : nil
            if let folder { ensureFolderExists(folder, in: &fresh) }
            if !fresh.files.contains(where: { $0.path == file.path }), let leaf = parts.last,
               let added = try? fresh.addFile(named: leaf, data: file.data, in: folder) {
                pendingWrites.insert(added)
            }
        }

        let openPath = selectedPath

        // Files that are not open can hold edits the write-through has not
        // written yet — Replace All across files, a symbol rename, a move that
        // updated references — and it waits 400 ms where this pass waits 250.
        // `fresh` has their old disk bytes, so adopting it as is would revert
        // them. Keep the in-memory bytes; the baseline stays at what disk
        // holds, so the write-through still sees them as unwritten.
        //
        // If another program changed the same file in that window there are
        // two versions and nothing to choose between them, so it goes through
        // the same prompt as the open file (one at a time). A second such file
        // in one pass, or one that isn't text, keeps the version edited here,
        // which is what the write-through would have done had the folder event
        // arrived a moment later.
        var siblingConflict: DiskConflict?
        var siblingConflictHash: Int?
        var keptWithoutPrompt: [String] = []
        for file in document.package.files
        where file.path != managed && file.path != openPath && editedHere.contains(file.path) {
            guard let baselineHash = diskFileSnapshot[file.path],
                  let diskHash = diskHashes[file.path] else { continue }
            let inMemoryHash = file.data.hashValue
            guard inMemoryHash != baselineHash, inMemoryHash != diskHash else { continue }
            if diskHash != baselineHash, siblingConflict == nil, file.isTextEditable {
                siblingConflict = DiskConflict(path: file.path, diskText: fresh.text(for: file.path))
                siblingConflictHash = inMemoryHash
            } else if diskHash != baselineHash {
                keptWithoutPrompt.append(file.path)
            }
            try? fresh.updateFileData(file.data, for: file.path)
        }
        // Not silently: the other program's version of these is about to be
        // overwritten by the write-through.
        if !keptWithoutPrompt.isEmpty {
            recordLog(
                "Kept the versions edited here",
                message: "Also changed on disk by another program: \(keptWithoutPrompt.sorted().joined(separator: ", ")).",
                level: .warning
            )
        }

        let openInPackage = fresh.files.contains { $0.path == openPath }
        let openReallyOnDisk = diskHashes[openPath] != nil
        let editorHash = Data(sourceText.utf8).hashValue
        // A genuine external change to the open file requires BOTH: (a) disk
        // changed vs our last-known baseline (else the disk merely lags our own
        // not-yet-flushed write-through and there is nothing external), AND (b)
        // disk differs from the editor (which self-suppresses our write-through
        // and the SwiftUI document autosave, both of which write the editor's
        // bytes). A file that exists only in memory has no on-disk version.
        let openDiskDiffersFromEditor = openReallyOnDisk
            && !pendingWrites.contains(openPath)
            && diskHashes[openPath] != diskFileSnapshot[openPath]
            && diskHashes[openPath] != editorHash
        let openDirty = openFileHasUnsavedEdits(openPath)
        let openDiskText = openReallyOnDisk ? fresh.text(for: openPath) : ""

        // Preserve in-app view state (directory mode keeps it in memory).
        fresh.state = document.package.state

        var conflict = false

        if openInPackage {
            fresh.selectedPath = openPath
            fresh.state.selectedFile = openPath
            if openDirty {
                // Keep the user's version in the package no matter what.
                try? fresh.updateFileData(Data(sourceText.utf8), for: openPath)
                conflict = openDiskDiffersFromEditor
            }
        } else if openDirty {
            // Open file deleted/renamed externally but has unsaved edits: re-add
            // it so the work survives. It is a pending write, so the write-through
            // re-creates it on disk.
            let parts = openPath.split(separator: "/").map(String.init)
            let folder = parts.count > 1 ? parts.dropLast().joined(separator: "/") : nil
            if let folder { ensureFolderExists(folder, in: &fresh) }
            if let leaf = parts.last,
               let added = try? fresh.addFile(named: leaf, data: Data(sourceText.utf8), in: folder) {
                pendingWrites.insert(added)
                fresh.selectedPath = added
                fresh.state.selectedFile = added
            }
        }

        // Never leave the selection pointing at a missing file. `fresh.selectedPath`
        // itself can be stale (the loader keeps the opened path even when deleted),
        // so repair it toward a guaranteed-valid file first.
        if !fresh.files.contains(where: { $0.path == fresh.selectedPath }) {
            fresh.selectedPath = fresh.compileTargetPath
        }
        if !fresh.files.contains(where: { $0.path == fresh.state.selectedFile }) {
            fresh.state.selectedFile = fresh.selectedPath
        }

        // Adopting what another program did is not an edit of ours: an undo
        // step for it would only take those files back out of the package.
        withoutDocumentUndo {
            document.package = fresh
        }

        // Clean open file changed externally -> reload its editor text from disk.
        if openDiskDiffersFromEditor, !openDirty,
           document.package.files.contains(where: { $0.path == openPath }) {
            let diskText = document.package.text(for: openPath)
            if sourceText != diskText {
                sourceText = diskText
                selectedRange = nil
                syncLanguageServiceFile(path: openPath, text: diskText, selectionRange: nil)
            }
        }

        // Something we created that another program has since rewritten or
        // removed is no longer ours alone to take off disk.
        writeThroughCreatedPaths = writeThroughCreatedPaths.filter { path in
            diskFolders.contains(path)
                || (diskHashes[path] != nil && diskHashes[path] == diskFileSnapshot[path])
        }

        // Re-baseline to the ACTUAL disk state (excluding in-memory-only pending
        // writes, so the write-through persists them). Keep a conflicted file
        // divergent and prompt.
        diskFileSnapshot = diskHashes
        diskFolderSnapshot = diskFolders
        diskMirrorGeneration += 1
        if conflict {
            diskFileSnapshot[openPath] = Data(sourceText.utf8).hashValue
            pendingConflict = DiskConflict(path: openPath, diskText: openDiskText)
        } else if let siblingConflict, let siblingConflictHash {
            // Baselined at the in-memory bytes, like the open file above, and
            // frozen by the write-through while the prompt is up.
            diskFileSnapshot[siblingConflict.path] = siblingConflictHash
            pendingConflict = siblingConflict
        }

        // The opened document, with the same policy as siblings: silently reload
        // when the editor is clean, prompt when it has unsaved edits. A sibling
        // conflict (if any) takes the single prompt first; we re-detect next pass.
        if let managed, managedChangedExternally, let managedDiskText, let managedDiskHash {
            if managedHasUnsavedEdits {
                if pendingConflict == nil {
                    pendingConflict = DiskConflict(path: managed, diskText: managedDiskText)
                    // The version being decided on is in hand, so the document
                    // may save meanwhile; it must, or its save wedges (see
                    // `acknowledgeManagedFileVersion`).
                    acknowledgeManagedFileVersion(modifiedAt: managedDiskDate)
                }
                // Leave the baseline divergent; resolving the prompt advances it.
            } else {
                reloadManagedFileFromDisk(managed, diskText: managedDiskText)
                managedFileDiskHash = managedDiskHash
                acknowledgeManagedFileVersion(modifiedAt: managedDiskDate)
            }
        } else if let managedDiskHash {
            // No external change (or our own save echoing back): keep the baseline
            // current so the next genuine change is detected.
            managedFileDiskHash = managedDiskHash
        }

        syncLanguageServiceWorkspace()
        refreshPreview()
    }

    /// In directory mode every package we install comes from the folder loader
    /// and carries its root. One without it was put there by the document
    /// system — Revert, a restored version — which reads only the opened
    /// `.typ`. That package says nothing about the folder, so it must never be
    /// mirrored to disk: re-read the folder around the document's new text
    /// instead. Returns true when the document had been replaced; if the
    /// folder can't be read right now, the next folder event retries.
    @discardableResult
    private func readoptFolderIfDocumentWasReplaced(previous: DocumentPackage?) -> Bool {
        guard let root = directoryModeRootURL, let openedURL = loadedTypstDirectoryFileURL,
              document.package.onDiskRootURL == nil else { return false }
        directorySyncTask?.cancel()
        directorySyncTask = nil
        guard var fresh = try? DocumentPackage(directoryURL: root, openedFileURL: openedURL) else {
            return true
        }

        // The opened file's text is the document system's to decide; its
        // on-disk bytes stay the baseline that text is compared against.
        let managed = documentManagedPath
        let managedDiskData = fresh.files.first { $0.path == managed }?.data
        let replacement = document.package.files.first { $0.path == managed }
            ?? document.package.files.first(where: \.isTypstSource)
        if let managed, let replacement, let managedDiskData, managedDiskData != replacement.data {
            try? fresh.updateFileData(replacement.data, for: managed)
        }

        // Keep the view where it was; the lone-file package knows none of it.
        if let previous, previous.onDiskRootURL != nil {
            fresh.state = previous.state
        }
        let openPath = fresh.files.contains { $0.path == selectedPath } ? selectedPath : fresh.selectedPath
        fresh.selectedPath = openPath
        fresh.state.selectedFile = openPath

        withoutDocumentUndo {
            document.package = fresh
        }
        resetDiskSnapshotFromPackage()
        managedFileDiskHash = managedDiskData?.hashValue
        reportSkippedFiles(fresh.skippedFiles)
        startCloudDownloads(for: fresh)
        reconcileViewStateWithPackage()
        syncLanguageServiceWorkspace()
        refreshPreview()
        return true
    }

    /// Adopt the opened document's on-disk bytes into the editor and package
    /// without writing disk (the file is SwiftUI-managed). Used both for a clean
    /// external change and for "Revert to Disk" on the opened document.
    private func reloadManagedFileFromDisk(_ path: String, diskText: String) {
        if selectedPath == path {
            sourceText = diskText
            selectedRange = nil
        }
        try? withoutDocumentUndo {
            try document.package.updateText(diskText, for: path)
        }
        syncLanguageServiceFile(path: path, text: diskText, selectionRange: nil)
        refreshPreview()
    }

    /// The opened file's modification date, which only the macOS document
    /// machinery cares about (see `acknowledgeManagedFileVersion`).
    private func managedFileModificationDate(at url: URL) -> Date? {
        #if os(macOS)
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        #else
        nil
        #endif
    }

    /// The NSDocument behind the opened file remembers the modification date it
    /// last read or wrote, and won't save over any other: the autosave fails
    /// with "The file has been changed by another application". Once we hold
    /// an external version ourselves — reloaded into the editor, or captured
    /// for our prompt — that sheet would only ask the same question again, so
    /// record the version as the one the document knows. Doing so at prompt
    /// time is essential, not just tidy: our alert is a sheet, and an autosave
    /// that fails behind another sheet cannot present its own, which leaves
    /// the document's save activity open for good (every later save, and ⌘S,
    /// then deadlocks). Nothing is at risk from a save during the prompt: the
    /// disk version is in the conflict, and Revert puts it back.
    ///
    /// `date` must have been read before the bytes it stands for; if the file
    /// has moved on since (a newer write nobody has seen, or the document's own
    /// save) the date is left alone, so a change nobody looked at is never masked.
    private func acknowledgeManagedFileVersion(modifiedAt date: Date?) {
        #if os(macOS)
        guard let date, let openedURL = loadedTypstDirectoryFileURL,
              managedFileModificationDate(at: openedURL) == date,
              let nsDocument = NSDocumentController.shared.document(for: openedURL),
              nsDocument.fileModificationDate != date else { return }
        nsDocument.fileModificationDate = date
        #endif
    }

    /// The opened file's bytes as they are on disk right now, hashed the way
    /// `managedFileDiskHash` is.
    private func currentManagedFileDiskHash() -> Int? {
        guard let url = loadedTypstDirectoryFileURL, let data = try? Data(contentsOf: url) else { return nil }
        return Data(String(decoding: data, as: UTF8.self).utf8).hashValue
    }

    /// After the user resolved a prompt about the opened document. Disk may
    /// hold either version by now — the document was free to save the editor's
    /// text while the prompt was up — so baseline whatever is there, or the
    /// next pass would take that interim save for a fresh external change and
    /// reload it over a revert. If disk and editor still differ, the document
    /// has to save the chosen text over it; normally it is already dirty.
    private func rebaselineManagedFileAfterConflict(_ conflict: DiskConflict) {
        let diskHash = currentManagedFileDiskHash()
        managedFileDiskHash = diskHash ?? Data(conflict.diskText.utf8).hashValue
        let editorText = conflict.path == selectedPath ? sourceText : document.package.text(for: conflict.path)
        guard diskHash != Data(editorText.utf8).hashValue else { return }
        #if os(macOS)
        guard let url = loadedTypstDirectoryFileURL,
              let nsDocument = NSDocumentController.shared.document(for: url),
              !nsDocument.isDocumentEdited else { return }
        nsDocument.updateChangeCount(.changeDone)
        #endif
    }

    private func resolveConflictKeepingMine(_ conflict: DiskConflict) {
        // Idempotent: a button tap and the alert's dismiss-binding can both fire.
        guard pendingConflict?.id == conflict.id else { return }
        pendingConflict = nil
        diskMirrorGeneration += 1
        // The opened document is SwiftUI-managed: don't write it ourselves (that
        // desyncs SwiftUI's change tracking). The editor keeps the user's text
        // and the document saves it over the external version.
        if conflict.path == documentManagedPath {
            rebaselineManagedFileAfterConflict(conflict)
            scheduleExternalReconcile()
            return
        }
        guard let root = directoryModeRootURL else { return }
        let data = Data(document.package.text(for: conflict.path).utf8)
        do {
            try data.write(to: root.appending(path: conflict.path), options: .atomic)
            diskFileSnapshot[conflict.path] = data.hashValue
        } catch {
            // Disk still has the other program's version. Baseline THAT, so
            // the user's text reads as unwritten — retried by the next sync,
            // kept by the next re-read — instead of as already saved.
            diskFileSnapshot[conflict.path] = Data(conflict.diskText.utf8).hashValue
            recordLog("Save failed", message: "\(conflict.path): \(error.localizedDescription)", level: .error, present: true)
        }
        // Drain any other changes batched while the prompt was up.
        scheduleExternalReconcile()
    }

    private func resolveConflictRevertingToDisk(_ conflict: DiskConflict) {
        guard pendingConflict?.id == conflict.id else { return }
        pendingConflict = nil
        diskMirrorGeneration += 1
        // The opened document is tracked apart from `diskFileSnapshot`; adopt the
        // disk bytes and advance its own baseline instead.
        if conflict.path == documentManagedPath {
            reloadManagedFileFromDisk(conflict.path, diskText: conflict.diskText)
            rebaselineManagedFileAfterConflict(conflict)
            scheduleExternalReconcile()
            return
        }
        if selectedPath == conflict.path {
            sourceText = conflict.diskText
            selectedRange = nil
        }
        try? withoutDocumentUndo {
            try document.package.updateText(conflict.diskText, for: conflict.path)
        }
        diskFileSnapshot[conflict.path] = Data(conflict.diskText.utf8).hashValue
        syncLanguageServiceFile(path: conflict.path, text: conflict.diskText, selectionRange: nil)
        refreshPreview()
        scheduleExternalReconcile()
    }

    private func packagePath(forFileURL url: URL) -> String? {
        guard let packageRootURL else { return nil }
        let rootPath = packageRootURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootPath + "/") else {
            return nil
        }
        return String(path.dropFirst(rootPath.count + 1))
    }

}
