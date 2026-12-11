// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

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

/// The app's settings. On the Mac, the content of the Settings window (the
/// `Settings` scene in `TypesetApp`), which stays open beside the documents
/// and closes like any window. On iPad and iPhone, a sheet over a document,
/// dismissed with Done.
///
/// Every setting is the app's, not one document's, so the pane reads and
/// writes the defaults itself; document windows follow the same keys.
struct WorkspaceSettingsPane: View {
    @AppStorage("appearance.theme") private var themePreferenceRaw = ThemePreference.system.rawValue
    @AppStorage("workspace.splitBehavior") private var splitBehaviorRaw = SplitBehavior.sideBySide.rawValue
    @AppStorage("workspace.tallSplitThreshold") private var tallSplitThreshold = 1.12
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
    @AppStorage("preview.separateWindow") private var previewInSeparateWindow = false
    @AppStorage("workspace.windowChrome") private var windowChromeRaw = WindowChromePreference.heavy.rawValue
    @AppStorage("workspace.distractionFreeWindowChrome") private var legacyDistractionFreeWindowChrome = false
    @AppStorage("editor.holdErrorPopupWhileEditing") private var holdErrorPopupWhileEditing = true
    @AppStorage("editor.showHelpAutomatically") private var showHelpAutomatically = true
    // Shares the editor's persisted font-size key, so this control and any
    // open editor stay in sync.
    @AppStorage("sourceEditor.fontSize") private var editorFontSize = SourceEditorFont.defaultSize
    // Read at document creation in `TypesetDocument.init()`; this control just
    // writes the same global key (default registered in `TypesetApp.init`).
    @AppStorage("newDocument.includesSampleContent") private var newDocumentIncludesSampleContent = true
    // The link button in the toolbar writes the same key.
    @AppStorage("preview.syncScrolling") private var syncScrolling = true
    #if os(macOS)
    // Snapshot of the sandbox folder grants, refreshed when the pane appears
    // and whenever a grant is added or revoked, so the list re-renders.
    @State private var grantedFolders: [String] = []
    #endif
    @State private var isShowingPackages = false
    /// Done, on iPad and iPhone. The Mac's Settings window has no Done: it
    /// closes like any other window.
    var onDismiss: () -> Void = {}

    var body: some View {
        #if os(iOS) || os(visionOS)
        NavigationStack {
            ScrollView {
                settingsContent
                    .padding(20)
                    .frame(maxWidth: 520, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDismiss)
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        #else
        ScrollView {
            settingsContent
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        // The width is the column the controls were laid out for; the
        // height is the reader's (the window opens at the scene's default
        // size, see `TypesetApp`).
        .frame(width: 420)
        .frame(minHeight: 320, maxHeight: .infinity)
        .background(VerticallyResizableWindow())
        // Document windows apply the theme too, but this window can be open
        // with none of them.
        .background(AppAppearanceConfigurator(themePreference: themePreference))
        #endif
    }

    private var settingsContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Editor")
                    .font(.subheadline.weight(.semibold))

                Toggle("Show Line Numbers", isOn: $showLineNumbers)
                Toggle("Spelling and Autocorrect in Prose", isOn: $spellCheckingEnabled)
                Toggle("Ignore Typst Commands and Arguments", isOn: $spellCheckingIgnoresCommands)
                    .disabled(!spellCheckingEnabled)
                Toggle("Update References When Renaming or Moving Files", isOn: $updateReferencesOnRename)
                Toggle("Hold Error Popups While Editing", isOn: $holdErrorPopupWhileEditing)

                Text("Errors in the paragraph you're editing keep their line tint, but the message popup waits until the caret leaves the paragraph.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle("Show Function Help Automatically", isOn: $showHelpAutomatically)

                Text("A function's signature and documentation pop up when the caret is on it; Escape hides the popup until the caret leaves the function. When this is off, use Show Function Help in the editor's context menu.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle("Scroll Code and Preview Together", isOn: $syncScrolling)

                Text("Scrolling either one brings the other to the same place in the document. Also the link button in the toolbar, and in the View menu.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("New Documents")
                    .font(.subheadline.weight(.semibold))

                Toggle("Include Sample Content", isOn: $newDocumentIncludesSampleContent)
                    .onChange(of: newDocumentIncludesSampleContent) { _, _ in
                        // Whoever has found the switch doesn't need pointing to it.
                        SampleContentTip().invalidate(reason: .actionPerformed)
                    }

                Text("Start new documents with a demonstration of Typst features instead of a blank file.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            #if os(macOS)
            // Theme and split-orientation controls are macOS-only. iOS follows
            // the system appearance and always shows panes side by side.
            VStack(alignment: .leading, spacing: 14) {
                Text("Application")
                    .font(.subheadline.weight(.semibold))

                VStack(alignment: .leading, spacing: 6) {
                    Text("Theme")
                        .font(.subheadline)
                    Picker("Theme", selection: themePreferenceBinding) {
                        ForEach(ThemePreference.allCases) { preference in
                            Text(preference.title)
                                .tag(preference)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Split Layout")
                        .font(.subheadline)
                    Picker("Split Layout", selection: splitBehaviorBinding) {
                        ForEach(SplitBehavior.allCases) { behavior in
                            Label(behavior.title, systemImage: behavior.symbolName)
                                .tag(behavior)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Tall Window Threshold")
                            .font(.subheadline)
                        Spacer()
                        Text(tallSplitThreshold, format: .number.precision(.fractionLength(2)))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    Slider(value: $tallSplitThreshold, in: 0.8...1.8, step: 0.02)
                        .disabled(splitBehavior != .automatic)
                }
                .opacity(splitBehavior == .automatic ? 1 : 0.45)

                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Preview in Separate Window", isOn: $previewInSeparateWindow)

                    Text("Show the preview in a window of its own instead of beside the code, on a second display for instance. Also in the View menu.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            #endif

            VStack(alignment: .leading, spacing: 10) {
                Toggle("Distraction-Free Mode", isOn: distractionFreeModeBinding)

                Text("Hide the toolbar and title bar until you move the pointer to the top of the window.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Editor Font Size")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("\(Int(editorFontSize.rounded())) pt")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Slider(
                    value: $editorFontSize,
                    in: SourceEditorFont.minimumSize...SourceEditorFont.maximumSize,
                    step: 1
                )
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Image Insert Template")
                    .font(.subheadline.weight(.semibold))

                TextField(SourceEditorDropSnippet.defaultImageTemplate, text: $imageInsertTemplate)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))

                Text("Use {path} for the dragged file path.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Figure Insert Template")
                    .font(.subheadline.weight(.semibold))

                TextField(SourceEditorDropSnippet.defaultFigureTemplate, text: $figureInsertTemplate, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .lineLimit(2...6)

                Text("Inserted with ⌥⌘F. Use {cursor} to place the caret.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Table Insert Template")
                    .font(.subheadline.weight(.semibold))

                TextField(SourceEditorDropSnippet.defaultTableTemplate, text: $tableInsertTemplate, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .lineLimit(2...6)

                Text("Inserted with ⌥⌘T. Use {cursor} to place the caret.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Preview Buffer Delay")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("\(previewRenderWarmupDelay, specifier: "%.2f")s")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Slider(value: $previewRenderWarmupDelay, in: 0...1, step: 0.05)

                Text("How long a freshly compiled page renders off-screen before it replaces the visible preview. Newer compiles restart the wait, so the preview updates when you pause typing.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Recompile Delay")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("\(previewAutoRetriggerDelay, specifier: "%.2f")s")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Slider(value: $previewAutoRetriggerDelay, in: 0...1, step: 0.05)

                Text("When Auto Preview is on, how long to wait after each compile before automatically recompiling again.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            #if os(macOS)
            VStack(alignment: .leading, spacing: 10) {
                Text("Export")
                    .font(.subheadline.weight(.semibold))

                Toggle("Export PDF on Close", isOn: $autoExportPDFOnClose)

                // Refines export on close, so it has nothing to act on
                // while that is off.
                Toggle("Keep the PDF Up to Date While Editing", isOn: $keepExportedPDFUpToDate)
                    .disabled(!autoExportPDFOnClose)

                Text("Rewrites the PDF next to your document each time an edited document compiles, not only when it closes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            #endif

            #if os(macOS)
            folderAccessSection
            #endif

            Button("Typst Packages…") { isShowingPackages = true }
                .sheet(isPresented: $isShowingPackages) {
                    PackagesSettingsView(onDismiss: { isShowingPackages = false })
                }

            VStack(alignment: .leading, spacing: 6) {
                Text("Typeset is made by Twarge LLC.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Link("hello@twarge.com", destination: URL(string: "mailto:hello@twarge.com")!)
                    .font(.footnote)
            }
        }
    }

    private var themePreference: ThemePreference {
        ThemePreference(rawValue: themePreferenceRaw) ?? .system
    }

    private var themePreferenceBinding: Binding<ThemePreference> {
        Binding {
            themePreference
        } set: { preference in
            themePreferenceRaw = preference.rawValue
        }
    }

    private var splitBehaviorBinding: Binding<SplitBehavior> {
        Binding {
            splitBehavior
        } set: { behavior in
            splitBehaviorRaw = behavior.rawValue
        }
    }

    private var splitBehavior: SplitBehavior {
        SplitBehavior(rawValue: splitBehaviorRaw) ?? .sideBySide
    }

    private var distractionFreeModeBinding: Binding<Bool> {
        Binding {
            WindowChromePreference.stored(
                raw: windowChromeRaw,
                legacyDistractionFree: legacyDistractionFreeWindowChrome
            ).usesDistractionFreeChrome
        } set: { isOn in
            let preference: WindowChromePreference = isOn ? .none : .heavy
            windowChromeRaw = preference.rawValue
            legacyDistractionFreeWindowChrome = preference.usesDistractionFreeChrome
        }
    }

    #if os(macOS)
    @ViewBuilder
    private var folderAccessSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Folder Access")
                .font(.subheadline.weight(.semibold))

            Text("Folders you've granted Typeset access to outside its sandbox.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if grantedFolders.isEmpty {
                Text("No folders granted.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 6) {
                    ForEach(grantedFolders, id: \.self) { path in
                        HStack(spacing: 8) {
                            Image(systemName: "folder")
                                .foregroundStyle(.secondary)
                            Text((path as NSString).abbreviatingWithTildeInPath)
                                .font(.callout)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(path)
                            Spacer(minLength: 8)
                            Button {
                                withAccessibleAnimation {
                                    FolderAccessStore.revokeAccess(toPath: path)
                                    grantedFolders = FolderAccessStore.grantedPaths()
                                }
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("Revoke access to \(path)")
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.secondary.opacity(0.1))
                        )
                    }
                }
            }
        }
        .onAppear { grantedFolders = FolderAccessStore.grantedPaths() }
        // Granted from a document while this window is open: switching on
        // Export PDF on Close above asks for one, for instance.
        .onReceive(NotificationCenter.default.publisher(for: FolderAccessStore.didChangeNotification)) { _ in
            grantedFolders = FolderAccessStore.grantedPaths()
        }
    }
    #endif
}

#if os(macOS)
/// SwiftUI makes a Settings window fixed-size, whatever its content allows.
/// This one's list is long, so it can be made taller or shorter: this puts
/// back the window's resize handle, and the content's frame (a fixed width,
/// a range of heights) keeps the resizing vertical.
private struct VerticallyResizableWindow: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        WindowView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? WindowView)?.makeWindowResizable()
    }

    final class WindowView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            makeWindowResizable()
        }

        func makeWindowResizable() {
            guard let window, !window.styleMask.contains(.resizable) else { return }
            window.styleMask.insert(.resizable)
        }
    }
}
#endif

/// Points from a new document's sample content to the setting that turns it
/// off. Shown on the Settings button, and only while the document still holds
/// the untouched sample: someone who opened their own file, or has started
/// writing, isn't wondering where the demonstration came from.
struct SampleContentTip: Tip {
    static let openSettingsActionID = "open-settings"

    var title: Text {
        Text("Prefer a Blank Page?")
    }

    var message: Text? {
        Text("New documents start with a demonstration of Typst. Turn off Include Sample Content in Settings to start empty.")
    }

    var image: Image? {
        Image(systemName: "doc.badge.gearshape")
    }

    var actions: [Action] {
        Action(id: Self.openSettingsActionID, title: "Open Settings")
    }
}
