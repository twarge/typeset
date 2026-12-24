// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import SwiftUI
import TipKit
import TypesetCore
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

@main
struct TypesetApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(TypesetAppDelegate.self) private var appDelegate
    #endif

    init() {
        TypesetBundledFonts.register()
        UserDefaults.standard.register(defaults: [
            "newDocument.includesSampleContent": true,
            "sourceEditor.showLineNumbers": false,
            "sourceEditor.spellChecking": true,
            "sourceEditor.spellCheckingIgnoresCommands": true,
            "export.autoPDFOnClose": false,
            "export.keepPDFUpToDate": true,
            "preview.renderWarmupDelay": 0.5,
            "preview.autoRetriggerDelay": 0.5,
            "preview.separateWindow": false,
            "preview.syncScrolling": true,
            "editor.holdErrorPopupWhileEditing": true,
            "editor.showHelpAutomatically": true,
            "developer.lspDebugLogging": false
        ])
        // With -ScreenshotMode YES: no tips, and a document to open (see
        // ScreenshotMode.swift). Before TipKit is configured.
        ScreenshotMode.start()
        // Tips are shown once each and remembered across launches; a failure
        // here only means none appear.
        try? Tips.configure([.displayFrequency(.immediate)])
        // The first compile otherwise pays for the system font scan (and the
        // rest of the compiler's one-time setup) while the user waits on it.
        TypstRuntime.warmUp()
        Self.removeStaleTemporaryItems()
        // A screenshot run's settings are its own launch arguments.
        if !ScreenshotMode.isOn {
            SettingsSync.shared.start()
        }
        DiagnosticReports.shared.start()
    }

    /// Drag exports, dropped files and iOS share exports are staged in the
    /// temporary directory and must outlive the gesture or sheet that made
    /// them, so nothing removes them at the time. Nothing from an earlier
    /// launch is still in use, though.
    private static func removeStaleTemporaryItems() {
        let temporaryDirectory = FileManager.default.temporaryDirectory
        Task.detached(priority: .utility) {
            for name in ["TypesetDragExports", "TypesetDroppedImages", "TypesetDroppedFiles", "TypesetExports"] {
                try? FileManager.default.removeItem(
                    at: temporaryDirectory.appending(path: name, directoryHint: .isDirectory)
                )
            }
        }
    }

    var body: some Scene {
        DocumentGroup { document in
            TypesetDocumentView(document: document)
                .screenshotWindow()
        } makeDocument: { configuration, _ in
            TypesetDocument(configuration: configuration)
        }
        .commands {
            SidebarCommands()
            TypesetCommands()
            #if os(macOS)
            TypesetAboutCommands()
            #endif
        }

        #if os(macOS)
        // A window of its own, as on any Mac app: it stays open beside the
        // documents, changes apply as they are made, and it closes like any
        // window. The scene also puts Settings… (⌘,) in the app menu,
        // available with no document open. It opens at this size the first
        // time, and at the height it was last given after that.
        Settings {
            WorkspaceSettingsPane()
        }
        .defaultSize(width: 420, height: 560)
        #endif

        #if os(iOS) || os(visionOS)
        DocumentGroupLaunchScene("Typeset") {
            // Use the plain `NewDocumentButton` (Apple's documented launch-scene
            // pattern). It delegates to the `DocumentGroup`'s `makeDocument:`
            // closure above, which both creates the document AND transitions to
            // the editor. The `for:contentType:prepareDocument:` variant we used
            // before saved the new package to Files but never presented the
            // editor (the editor's `onAppear` never fired).
            NewDocumentButton("Create Document")
        } background: {
            Color.clear
        }
        #endif
    }
}

#if os(iOS) || os(visionOS)
/// Opens an additional window on iPadOS.
///
/// SwiftUI has no route to this for a document app: `newDocument` is
/// macOS-only and `openWindow` addresses a `WindowGroup` by identifier, which
/// a `DocumentGroup` doesn't have. UIKit's scene activation is the supported
/// path — the new scene starts at the document launcher, the same place the
/// app opens from cold.
@MainActor
enum TypesetWindowOpener {
    /// False on iPhone, which never allows more than one scene, so the menu
    /// item can be disabled rather than failing when invoked.
    static var isSupported: Bool {
        UIApplication.shared.supportsMultipleScenes
    }

    static func openNewWindow() {
        guard isSupported else { return }
        UIApplication.shared.activateSceneSession(
            for: UISceneSessionActivationRequest()
        ) { error in
            typesetLSPDebug("new window failed: \(error.localizedDescription)")
        }
    }
}
#endif

struct TypesetCommandSet: Equatable {
    var showSource: () -> Void
    var showSourceAndPreview: () -> Void
    var showPreview: () -> Void
    /// Moves the preview out to a window of its own, or back into the
    /// document window (macOS).
    var setPreviewInSeparateWindow: (Bool) -> Void
    var exportPDF: () -> Void
    var exportPDFToDefaultLocation: () -> Void
    var canExportPDFToDefaultLocation: Bool
    var printDocument: () -> Void
    var sharePDF: () -> Void
    var newFolder: () -> Void
    var toggleLogs: () -> Void
    var requestCompletion: () -> Void
    var showFindReplace: () -> Void
    var useSelectionForFind: () -> Void
    var showFindInFiles: () -> Void
    var findNext: () -> Void
    var findPrevious: () -> Void
    var replaceCurrentMatch: () -> Void
    var toggleParagraphComment: () -> Void
    var expandSelection: () -> Void
    var shrinkSelection: () -> Void
    var canShrinkSelection: Bool
    var goToDefinition: () -> Void
    var findReferences: () -> Void
    var renameSymbol: () -> Void
    var goToNextIssue: () -> Void
    var goToPreviousIssue: () -> Void
    /// Whether the document has any errors or warnings to go to.
    var hasIssues: Bool
    var showCodeActions: () -> Void
    var formatDocument: () -> Void
    var formatSelection: () -> Void
    var insertFigure: () -> Void
    var insertTable: () -> Void
    var insertPythonScript: () -> Void
    var drawSymbol: () -> Void
    var showLineNumbers: Bool
    var setShowLineNumbers: (Bool) -> Void
    /// Settings… on iPadOS, a sheet over the document. The Mac's menu item
    /// comes from the `Settings` scene.
    var showSettings: () -> Void
    /// The document these commands act on. Several of them read it (where an
    /// export goes, which bundle is compiled in place), and it is not state,
    /// so it has to be part of the comparison below.
    var documentURL: URL? = nil

    // The workspace rebuilds a fresh `TypesetCommandSet` on every body
    // evaluation and publishes it via `.focusedSceneValue`. Closures aren't
    // comparable, so without an `Equatable` conformance SwiftUI treats every
    // republish as a change, re-invalidates the publishing view, and spins an
    // infinite render loop (blank editor on iOS). The closures only ever act
    // on live `@State` storage, so two command sets are equivalent for focus
    // purposes when their value-typed inputs match — compare only those. The
    // one thing the closures read that is NOT state is the view's `fileURL`:
    // without it here, renaming or moving a document left the menus holding
    // closures that still exported next to the old location.
    static func == (lhs: TypesetCommandSet, rhs: TypesetCommandSet) -> Bool {
        lhs.documentURL == rhs.documentURL &&
        lhs.canExportPDFToDefaultLocation == rhs.canExportPDFToDefaultLocation &&
        lhs.canShrinkSelection == rhs.canShrinkSelection &&
        lhs.hasIssues == rhs.hasIssues &&
        lhs.showLineNumbers == rhs.showLineNumbers
    }
}

struct TypesetCommandSetKey: FocusedValueKey {
    typealias Value = TypesetCommandSet
}

extension FocusedValues {
    var typesetCommands: TypesetCommandSet? {
        get { self[TypesetCommandSetKey.self] }
        set { self[TypesetCommandSetKey.self] = newValue }
    }
}

struct TypesetCommands: Commands {
    @FocusedValue(\.typesetCommands) private var commands
    #if os(macOS)
    @AppStorage("preview.separateWindow") private var previewInSeparateWindow = false
    #endif
    @AppStorage("preview.syncScrolling") private var syncScrolling = true
    @AppStorage("editor.showHelpAutomatically") private var showHelpAutomatically = true

    var body: some Commands {
        CommandGroup(after: .newItem) {
            // macOS gets ⌘N from the DocumentGroup itself (New Document, which
            // opens in its own window). iPadOS gets no such command, so add it
            // here; on iPhone it stays disabled, since there is only ever one
            // scene.
            #if os(iOS) || os(visionOS)
            Button("New Window") {
                TypesetWindowOpener.openNewWindow()
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(!TypesetWindowOpener.isSupported)
            #endif

            Button("New Folder") {
                commands?.newFolder()
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(commands == nil)
        }

        CommandGroup(after: .saveItem) {
            Button("Export PDF…") {
                commands?.exportPDF()
            }
            .disabled(commands == nil)

            Button("Export PDF to Default Location") {
                commands?.exportPDFToDefaultLocation()
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(commands == nil || commands?.canExportPDFToDefaultLocation != true)

            #if os(macOS)
            // iOS shares from the toolbar's Share button, which is its export.
            Button("Share PDF…") {
                commands?.sharePDF()
            }
            .disabled(commands == nil)
            #endif
        }

        CommandGroup(replacing: .printItem) {
            Button("Print…") {
                commands?.printDocument()
            }
            .keyboardShortcut("p", modifiers: .command)
            .disabled(commands == nil)
        }

        CommandGroup(after: .pasteboard) {
            Divider()

            Button("Find and Replace…") {
                commands?.showFindReplace()
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(commands == nil)

            Button("Find in Files…") {
                commands?.showFindInFiles()
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(commands == nil)

            Button("Find Next") {
                commands?.findNext()
            }
            .keyboardShortcut("g", modifiers: .command)
            .disabled(commands == nil)

            Button("Find Previous") {
                commands?.findPrevious()
            }
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .disabled(commands == nil)

            Button("Use Selection for Find") {
                commands?.useSelectionForFind()
            }
            .keyboardShortcut("e", modifiers: .command)
            .disabled(commands == nil)

            Button("Replace") {
                commands?.replaceCurrentMatch()
            }
            .disabled(commands == nil)

            Button("Toggle Comment") {
                commands?.toggleParagraphComment()
            }
            .keyboardShortcut("/", modifiers: .command)
            .disabled(commands == nil)

            Button("Expand Selection") {
                commands?.expandSelection()
            }
            .keyboardShortcut(.rightArrow, modifiers: [.command, .control, .shift])
            .disabled(commands == nil)

            Button("Shrink Selection") {
                commands?.shrinkSelection()
            }
            .keyboardShortcut(.leftArrow, modifiers: [.command, .control, .shift])
            .disabled(commands == nil || commands?.canShrinkSelection != true)

            Button("Quick Actions…") {
                commands?.showCodeActions()
            }
            .keyboardShortcut(".", modifiers: .command)
            .disabled(commands == nil)

            Divider()

            Button("Format Document") {
                commands?.formatDocument()
            }
            .keyboardShortcut("f", modifiers: [.option, .shift])
            .disabled(commands == nil)

            Button("Format Selection") {
                commands?.formatSelection()
            }
            .disabled(commands == nil)
        }

        CommandMenu("Navigate") {
            Button("Go to Definition") {
                commands?.goToDefinition()
            }
            .keyboardShortcut("j", modifiers: [.command, .control])
            .disabled(commands == nil)

            Button("Find References") {
                commands?.findReferences()
            }
            .keyboardShortcut("j", modifiers: [.command, .control, .shift])
            .disabled(commands == nil)

            Button("Rename Symbol…") {
                commands?.renameSymbol()
            }
            .keyboardShortcut("r", modifiers: [.command, .control])
            .disabled(commands == nil)

            Divider()

            // Goes to the issue and shows its popup, even one that was
            // dismissed. Xcode's keys for the same.
            Button("Next Issue") {
                commands?.goToNextIssue()
            }
            .keyboardShortcut("'", modifiers: .command)
            .disabled(commands?.hasIssues != true)

            Button("Previous Issue") {
                commands?.goToPreviousIssue()
            }
            .keyboardShortcut("\"", modifiers: .command)
            .disabled(commands?.hasIssues != true)
        }

        CommandMenu("Insert") {
            Button("Insert Figure") {
                commands?.insertFigure()
            }
            .keyboardShortcut("f", modifiers: [.command, .option])
            .disabled(commands == nil)

            Button("Insert Table") {
                commands?.insertTable()
            }
            .keyboardShortcut("t", modifiers: [.command, .option])
            .disabled(commands == nil)

            Button("Draw Symbol…") {
                commands?.drawSymbol()
            }
            .disabled(commands == nil)

            Divider()

            Button("Insert Python Script") {
                commands?.insertPythonScript()
            }
            .keyboardShortcut("p", modifiers: [.command, .option])
            .disabled(commands == nil)
        }

        CommandGroup(after: .sidebar) {
            Button("Show Source") {
                commands?.showSource()
            }
            .keyboardShortcut("1", modifiers: .command)
            .disabled(commands == nil)

            Button("Show Source and Preview") {
                commands?.showSourceAndPreview()
            }
            .keyboardShortcut("2", modifiers: .command)
            .disabled(commands == nil)

            Button("Show Preview") {
                commands?.showPreview()
            }
            .keyboardShortcut("3", modifiers: .command)
            .disabled(commands == nil)

            #if os(macOS)
            // The setting is the app's rather than one document's, so it can
            // be changed with no document open. With one open, the change
            // goes through its window, which also brings its preview up.
            Toggle("Preview in Separate Window", isOn: Binding(
                get: { previewInSeparateWindow },
                set: { isOn in
                    if let commands {
                        commands.setPreviewInSeparateWindow(isOn)
                    } else {
                        previewInSeparateWindow = isOn
                    }
                }
            ))
            #endif

            // Also the link button between the two pane buttons in the
            // toolbar.
            Toggle("Scroll Code and Preview Together", isOn: $syncScrolling)

            Divider()

            Button("Show Logs") {
                commands?.toggleLogs()
            }
            .keyboardShortcut("l", modifiers: [.command, .option])
            .disabled(commands == nil)

            // Also the speech-bubble button in the toolbar, and in Settings.
            Toggle("Show Function Help Automatically", isOn: $showHelpAutomatically)

            Toggle("Show Line Numbers", isOn: Binding(
                get: { commands?.showLineNumbers ?? false },
                set: { commands?.setShowLineNumbers($0) }
            ))
            .disabled(commands == nil)

            Button("Complete") {
                commands?.requestCompletion()
            }
            .keyboardShortcut(" ", modifiers: .command)
            .disabled(commands == nil)
        }

        // Settings… belongs in the app menu (after About), not the View menu.
        // On the Mac the `Settings` scene puts it there; iPadOS needs it
        // added, opening the sheet over the document.
        #if os(iOS) || os(visionOS)
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                commands?.showSettings()
            }
            .disabled(commands == nil)
        }
        #endif
    }
}

#if os(macOS)
struct TypesetAboutCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Typeset") {
                TypesetAboutPanel.show()
            }
        }
    }
}

@MainActor
private enum TypesetAboutPanel {
    private static let makerText = "Typeset is made by Twarge LLC."
    private static let supportEmail = "hello@twarge.com"

    static func show() {
        NSApplication.shared.orderFrontStandardAboutPanel(options: [
            .applicationName: "Typeset",
            .applicationVersion: value(for: "CFBundleShortVersionString") ?? "1.0",
            .version: value(for: "CFBundleVersion") ?? "1",
            .credits: credits
        ])
        NSApp.activate(ignoringOtherApps: true)
    }

    private static var credits: NSAttributedString {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.paragraphSpacing = 6

        let text = "\(makerText)\n\(supportEmail)\n\nTypst \(TypstRuntime.typstVersion)\n\n\(acknowledgementText)"
        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraphStyle
            ]
        )

        if let emailRange = text.range(of: supportEmail),
           let mailURL = URL(string: "mailto:\(supportEmail)") {
            let nsRange = NSRange(emailRange, in: text)
            attributed.addAttributes([
                .link: mailURL,
                .foregroundColor: NSColor.linkColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue
            ], range: nsRange)
        }

        return attributed
    }

    private static var acknowledgementText: String {
        [
            text(named: "Acknowledgements"),
            section("Typst License", file: "Typst-LICENSE"),
            section("Typst Third-Party Notices", file: "Typst-NOTICE"),
            section("Tinymist License", file: "Tinymist-LICENSE"),
            section("Tinymist cmark-writer License", file: "Tinymist-cmark-writer-LICENSE"),
            section("OpenCV License", file: "OpenCV-LICENSE"),
            section("Fira Code License", file: "FiraCode-LICENSE"),
            section("Noto Sans CJK License", file: "NotoSansCJK-LICENSE"),
            section("Typst Packages", file: "TypstPackages-NOTICE"),
            section("GNU General Public License 3.0", file: "GPL-3.0"),
            section("Eclipse Public License 2.0", file: "EPL-2.0")
        ]
        .filter { !$0.isEmpty }
        .joined(separator: "\n\n")
    }

    private static func section(_ title: String, file: String) -> String {
        let body = text(named: file)
        guard !body.isEmpty else { return "" }
        return "\(title)\n\n\(body)"
    }

    private static func text(named name: String) -> String {
        guard let url = Bundle.main.url(forResource: name, withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8)
        else {
            return ""
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func value(for key: String) -> String? {
        Bundle.main.object(forInfoDictionaryKey: key) as? String
    }
}
#endif
