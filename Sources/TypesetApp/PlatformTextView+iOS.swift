// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import SwiftUI
import TypesetCore
import UniformTypeIdentifiers
import OSLog
import CoreText

#if os(macOS)
import AppKit
#else
import UIKit
#endif

#if !os(macOS)
struct PlatformTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var selectedRange: NSRange?
    var isEditable: Bool
    var focusRequest: Int
    var commentToggleRequest: Int
    var snippetInsertion: EditorSnippetInsertion?
    var textReplacement: EditorTextReplacement?
    var handledRequests: HandledEditorRequests
    var insertableImagePaths: Set<String>
    var insertableTypstPaths: Set<String>
    var imageInsertTemplate: String
    var onImportExternalFile: @MainActor (URL) -> String?
    var onImportPastedImage: @MainActor (Data, String) -> String?
    var diagnostics: [TypstSourceDiagnostic]
    var proseRanges: [TypstProseRange]
    var proseRangesAreCurrent: Bool
    var showLineNumbers: Bool
    var spellCheckingEnabled: Bool
    var syntax: SourceSyntax
    var onTextChange: (String, NSRange) -> Void
    var onSelectionChange: (NSRange) -> Void
    var isCompletionPresented: Bool
    var onCompletionMove: (Int) -> Void
    var onCompletionAccept: () -> Void
    var onCompletionDismiss: () -> Void
    var isPopoverDismissible: Bool
    var onPopoverDismiss: () -> Void
    var onShowFunctionHelp: (NSRange, CGPoint) -> Void
    var onShowSignatureHelp: (NSRange, CGPoint) -> Void
    var onGoToDefinition: (NSRange, CGPoint) -> Void
    /// A ⌘-click with a pointer and a hardware keyboard, at a UTF-16 offset.
    var onCommandClick: (Int) -> Void = { _ in }
    /// "Show in Preview" from the edit menu, at a UTF-16 offset.
    var onRevealInPreview: (Int) -> Void = { _ in }
    var onFindReferences: (NSRange, CGPoint) -> Void
    var onRenameSymbol: (NSRange, CGPoint) -> Void
    var onShowCodeActions: (NSRange, CGPoint) -> Void
    var onEditorInteraction: () -> Void
    var onScrollOffsetChange: (CGFloat) -> Void
    var onLanguageOverlayAnchorChange: (CGPoint) -> Void
    var onScrollFractionChange: (Double) -> Void = { _ in }
    var scrollRestore: SourceEditorScrollRestore?
    /// Set while the editor scrolls together with the preview.
    var scrollSync: EditorScrollSync?
    @Binding var isPackageDropTargeted: Bool
    @Binding var fontSize: Double

    func makeUIView(context: Context) -> UITextView {
        let textView = PackageTextView()
        textView.autocorrectionType = .no
        textView.spellCheckingType = .no
        textView.autocapitalizationType = .none
        // Literal characters only: Typst does its own smart-quote/dash
        // substitution at compile time, and bracket pairing needs to see
        // straight quotes. (The macOS editor disables the equivalents.)
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.smartInsertDeleteType = .no
        // Proofreading and rewriting in place, but none of the panels that
        // would take over the editor; the delegate keeps it to prose.
        textView.writingToolsBehavior = .limited
        textView.font = context.coordinator.font()
        textView.delegate = context.coordinator
        textView.textDropDelegate = context.coordinator
        // ⌘-click, where there is a pointer and a keyboard to do it with.
        // Alongside the text view's own taps, which still place the caret.
        let commandClick = UITapGestureRecognizer(
            target: context.coordinator, action: #selector(Coordinator.handleCommandClick(_:))
        )
        commandClick.delegate = context.coordinator
        commandClick.cancelsTouchesInView = false
        textView.addGestureRecognizer(commandClick)
        context.coordinator.commandClickRecognizer = commandClick
        // Dedicated drop interaction for raw image data (Photos, etc.), which
        // the text drop delegate above doesn't receive.
        textView.addInteraction(UIDropInteraction(delegate: context.coordinator))
        textView.textContainerInset = UIEdgeInsets(top: 18, left: 14, bottom: 18, right: 14)
        // Pinch-to-zoom is intentionally not installed: the editor font size is
        // controlled from Settings instead, so a stray pinch can't rescale the
        // code (and won't fight the document/preview gestures).
        textView.onPasteImage = { [weak coordinator = context.coordinator] data, suggestedName in
            coordinator?.snippetForPastedImage(data: data, suggestedName: suggestedName)
        }
        textView.onPasteExternalFile = { [weak coordinator = context.coordinator] url in
            coordinator?.snippetForExternalFile(url)
        }
        textView.equationInsertion = { [weak coordinator = context.coordinator, weak textView] code in
            guard let coordinator, let textView else { return nil }
            return coordinator.equationInsertion(code, in: textView, replacing: textView.selectedRange)
        }
        textView.onCompletionKey = { [weak coordinator = context.coordinator] action in
            coordinator?.handleCompletionKey(action) == true
        }
        textView.isCompletionPresented = isCompletionPresented
        textView.isPopoverDismissible = isPopoverDismissible
        textView.onPopoverDismiss = onPopoverDismiss
        context.coordinator.textView = textView
        context.coordinator.applyHighlighting(to: textView, text: text)
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        context.coordinator.textView = textView
        context.coordinator.insertableImagePaths = insertableImagePaths
        context.coordinator.insertableTypstPaths = insertableTypstPaths
        context.coordinator.imageInsertTemplate = imageInsertTemplate
        context.coordinator.onImportExternalFile = onImportExternalFile
        context.coordinator.onImportPastedImage = onImportPastedImage
        context.coordinator.diagnostics = diagnostics
        (textView as? PackageTextView)?.inlineDiagnostics = diagnostics
        context.coordinator.updateProseRanges(
            proseRanges,
            isCurrent: proseRangesAreCurrent,
            representedText: text
        )
        context.coordinator.spellCheckingEnabled = spellCheckingEnabled
        context.coordinator.syntax = syntax
        context.coordinator.onTextChange = onTextChange
        context.coordinator.onSelectionChange = onSelectionChange
        context.coordinator.isCompletionPresented = isCompletionPresented
        context.coordinator.onCompletionMove = onCompletionMove
        context.coordinator.onCompletionAccept = onCompletionAccept
        context.coordinator.onCompletionDismiss = onCompletionDismiss
        context.coordinator.onEditorInteraction = onEditorInteraction
        context.coordinator.onScrollOffsetChange = onScrollOffsetChange
        context.coordinator.onLanguageOverlayAnchorChange = onLanguageOverlayAnchorChange
        context.coordinator.onShowFunctionHelp = onShowFunctionHelp
        context.coordinator.onShowSignatureHelp = onShowSignatureHelp
        context.coordinator.onGoToDefinition = onGoToDefinition
        context.coordinator.onCommandClick = onCommandClick
        context.coordinator.onRevealInPreview = onRevealInPreview
        context.coordinator.onFindReferences = onFindReferences
        context.coordinator.onRenameSymbol = onRenameSymbol
        context.coordinator.onShowCodeActions = onShowCodeActions
        context.coordinator.updateScrollSync(scrollSync)
        if let packageTextView = textView as? PackageTextView {
            packageTextView.onPasteImage = { [weak coordinator = context.coordinator] data, suggestedName in
                coordinator?.snippetForPastedImage(data: data, suggestedName: suggestedName)
            }
            packageTextView.onPasteExternalFile = { [weak coordinator = context.coordinator] url in
                coordinator?.snippetForExternalFile(url)
            }
            packageTextView.onCompletionKey = { [weak coordinator = context.coordinator] action in
                coordinator?.handleCompletionKey(action) == true
            }
            packageTextView.isCompletionPresented = isCompletionPresented
            packageTextView.isPopoverDismissible = isPopoverDismissible
            packageTextView.onPopoverDismiss = onPopoverDismiss
        }
        context.coordinator.isPackageDropTargeted = $isPackageDropTargeted
        context.coordinator.updateFontSize(fontSize, in: textView)
        textView.textContainerInset = UIEdgeInsets(top: 18, left: 14, bottom: 18, right: 14)
        let annotationsChanged = context.coordinator.consumeAnnotationChanges(
            diagnostics: diagnostics,
            proseRanges: context.coordinator.proseRanges,
            spellCheckingEnabled: spellCheckingEnabled
        )

        if textView.text != text {
            // Marked text makes `textView.text` disagree with the binding
            // without any edit having been committed: inline predictive text,
            // IME composition, and dictation all stage input as marked text.
            // Replacing the storage then would cancel the composition
            // mid-keystroke and eat letters typed since the last binding
            // round-trip.
            if textView.markedTextRange != nil ||
                context.coordinator.shouldKeepNativeText(textView.text, representedText: text) {
                context.coordinator.scheduleRepaint(in: textView)
            } else {
                context.coordinator.applyHighlighting(to: textView, text: text)
            }
        } else {
            context.coordinator.markRepresentedTextSynced(text)
            if annotationsChanged {
                context.coordinator.scheduleRepaint(in: textView)
            }
        }
        textView.isEditable = isEditable

        if let requestedRange = selectedRange {
            // The request can be for a text the native view hasn't caught up
            // with (or has moved past); never hand UIKit a range outside it.
            let length = (textView.text as NSString).length
            let location = min(max(0, requestedRange.location), length)
            let selectedRange = NSRange(
                location: location,
                length: min(max(0, requestedRange.length), length - location)
            )
            if textView.selectedRange != selectedRange {
                textView.selectedRange = selectedRange
                textView.scrollRangeToVisible(selectedRange)
                context.coordinator.reportNavigationToScrollSync()
            }
            DispatchQueue.main.async {
                self.selectedRange = nil
            }
        }
        context.coordinator.toggleCommentIfNeeded(commentToggleRequest, in: textView)
        context.coordinator.insertSnippetIfNeeded(snippetInsertion, in: textView)
        context.coordinator.applyTextReplacementIfNeeded(textReplacement, in: textView)
        context.coordinator.focusIfNeeded(focusRequest, textView: textView)
        #if os(iOS)
        context.coordinator.updateSketchKeyboard(context.environment.sketchKeyboard, in: textView)
        #endif
        context.coordinator.onScrollFractionChange = onScrollFractionChange
        context.coordinator.restoreScrollIfNeeded(scrollRestore, in: textView)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            text: $text,
            fontSize: $fontSize,
            handledRequests: handledRequests,
            insertableImagePaths: insertableImagePaths,
            insertableTypstPaths: insertableTypstPaths,
            imageInsertTemplate: imageInsertTemplate,
            onImportExternalFile: onImportExternalFile,
            onImportPastedImage: onImportPastedImage,
            diagnostics: diagnostics,
            proseRanges: proseRanges,
            proseRangesAreCurrent: proseRangesAreCurrent,
            spellCheckingEnabled: spellCheckingEnabled,
            syntax: syntax,
            onTextChange: onTextChange,
            onSelectionChange: onSelectionChange,
            isCompletionPresented: isCompletionPresented,
            onCompletionMove: onCompletionMove,
            onCompletionAccept: onCompletionAccept,
            onCompletionDismiss: onCompletionDismiss,
            onEditorInteraction: onEditorInteraction,
            onScrollOffsetChange: onScrollOffsetChange,
            onLanguageOverlayAnchorChange: onLanguageOverlayAnchorChange,
            onShowFunctionHelp: onShowFunctionHelp,
            onShowSignatureHelp: onShowSignatureHelp,
            onGoToDefinition: onGoToDefinition,
            onFindReferences: onFindReferences,
            onRenameSymbol: onRenameSymbol,
            onShowCodeActions: onShowCodeActions,
            isPackageDropTargeted: $isPackageDropTargeted
        )
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate, UITextDropDelegate, UIDropInteractionDelegate, UIGestureRecognizerDelegate {
        var onCommandClick: (Int) -> Void = { _ in }
        var onRevealInPreview: (Int) -> Void = { _ in }
        weak var commandClickRecognizer: UITapGestureRecognizer?

        @objc func handleCommandClick(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let textView = recognizer.view as? UITextView,
                  let position = textView.closestPosition(to: recognizer.location(in: textView)) else { return }
            onCommandClick(textView.offset(from: textView.beginningOfDocument, to: position))
        }

        /// The recognizer is for ⌘-clicks only; every other tap is the text
        /// view's alone.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive event: UIEvent) -> Bool {
            gestureRecognizer !== commandClickRecognizer || event.modifierFlags.contains(.command)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            gestureRecognizer === commandClickRecognizer
        }

        @Binding var text: String
        @Binding var fontSize: Double
        weak var textView: UITextView?
        var onScrollFractionChange: ((Double) -> Void)?
        private var lastScrollRestoreToken = 0
        private var isRestoringScroll = false
        /// The link to the preview while the two scroll together.
        private var scrollSync: PreviewScrollSync?
        /// Whether the selection being revealed takes the preview along: not
        /// when a tap in the preview is what chose it.
        private var revealLeadsScrollSync = false
        var insertableImagePaths: Set<String>
        var insertableTypstPaths: Set<String>
        var imageInsertTemplate: String
        var onImportExternalFile: @MainActor (URL) -> String?
        var onImportPastedImage: @MainActor (Data, String) -> String?
        var diagnostics: [TypstSourceDiagnostic]
        var proseRanges: [TypstProseRange]
        var proseRangesAreCurrent: Bool
        var spellCheckingEnabled: Bool
        var syntax: SourceSyntax
        var onTextChange: (String, NSRange) -> Void
        var onSelectionChange: (NSRange) -> Void
        var isCompletionPresented: Bool
        var onCompletionMove: (Int) -> Void
        var onCompletionAccept: () -> Void
        var onCompletionDismiss: () -> Void
        var onEditorInteraction: () -> Void
        var onScrollOffsetChange: (CGFloat) -> Void
        var onLanguageOverlayAnchorChange: (CGPoint) -> Void
        var onShowFunctionHelp: (NSRange, CGPoint) -> Void
        var onShowSignatureHelp: (NSRange, CGPoint) -> Void
        var onGoToDefinition: (NSRange, CGPoint) -> Void
        var onFindReferences: (NSRange, CGPoint) -> Void
        var onRenameSymbol: (NSRange, CGPoint) -> Void
        var onShowCodeActions: (NSRange, CGPoint) -> Void
        var isPackageDropTargeted: Binding<Bool>
        private var isApplyingHighlighting = false
        private var isApplyingPairEdit = false
        private var isApplyingAutocorrectionEdit = false
        private var autocorrectionProseRanges: [TypstProseRange]
        private var autocorrectionTextLength: Int
        private var gestureStartFontSize = SourceEditorFont.defaultSize
        private var gestureCurrentFontSize = SourceEditorFont.defaultSize
        private var appliedFontSize = 0.0
        /// False until the document's text has first been put in the view.
        /// That load is not an edit; every later change of the binding is.
        private var hasLoadedInitialText = false
        private var lastFocusRequest = 0
        private let handledRequests: HandledEditorRequests
        private var nativeTextAwaitingBinding: String?
        private var scheduledRepaintTask: Task<Void, Never>?
        private var renderedDiagnostics: [TypstSourceDiagnostic] = []
        private var renderedProseRanges: [TypstProseRange] = []
        private var renderedSpellCheckingEnabled = false
        private let spellChecker = UITextChecker()
        private var lastSentSelection = NSRange(location: NSNotFound, length: 0)
        private var lastLanguageOverlayAnchor: CGPoint?
        private var isLanguageOverlayAnchorUpdatePending = false

        deinit {
            scheduledRepaintTask?.cancel()
        }

        init(
            text: Binding<String>,
            fontSize: Binding<Double>,
            handledRequests: HandledEditorRequests,
            insertableImagePaths: Set<String>,
            insertableTypstPaths: Set<String>,
            imageInsertTemplate: String,
            onImportExternalFile: @escaping @MainActor (URL) -> String?,
            onImportPastedImage: @escaping @MainActor (Data, String) -> String?,
            diagnostics: [TypstSourceDiagnostic],
            proseRanges: [TypstProseRange],
            proseRangesAreCurrent: Bool,
            spellCheckingEnabled: Bool,
            syntax: SourceSyntax,
            onTextChange: @escaping (String, NSRange) -> Void,
            onSelectionChange: @escaping (NSRange) -> Void,
            isCompletionPresented: Bool,
            onCompletionMove: @escaping (Int) -> Void,
            onCompletionAccept: @escaping () -> Void,
            onCompletionDismiss: @escaping () -> Void,
            onEditorInteraction: @escaping () -> Void,
            onScrollOffsetChange: @escaping (CGFloat) -> Void,
            onLanguageOverlayAnchorChange: @escaping (CGPoint) -> Void,
            onShowFunctionHelp: @escaping (NSRange, CGPoint) -> Void,
            onShowSignatureHelp: @escaping (NSRange, CGPoint) -> Void,
            onGoToDefinition: @escaping (NSRange, CGPoint) -> Void,
            onFindReferences: @escaping (NSRange, CGPoint) -> Void,
            onRenameSymbol: @escaping (NSRange, CGPoint) -> Void,
            onShowCodeActions: @escaping (NSRange, CGPoint) -> Void,
            isPackageDropTargeted: Binding<Bool>
        ) {
            _text = text
            _fontSize = fontSize
            self.handledRequests = handledRequests
            self.insertableImagePaths = insertableImagePaths
            self.insertableTypstPaths = insertableTypstPaths
            self.imageInsertTemplate = imageInsertTemplate
            self.onImportExternalFile = onImportExternalFile
            self.onImportPastedImage = onImportPastedImage
            self.diagnostics = diagnostics
            self.proseRanges = proseRanges
            self.proseRangesAreCurrent = proseRangesAreCurrent
            self.spellCheckingEnabled = spellCheckingEnabled
            self.syntax = syntax
            self.autocorrectionProseRanges = proseRangesAreCurrent ? proseRanges : []
            self.autocorrectionTextLength = (text.wrappedValue as NSString).length
            self.onTextChange = onTextChange
            self.onSelectionChange = onSelectionChange
            self.isCompletionPresented = isCompletionPresented
            self.onCompletionMove = onCompletionMove
            self.onCompletionAccept = onCompletionAccept
            self.onCompletionDismiss = onCompletionDismiss
            self.onEditorInteraction = onEditorInteraction
            self.onScrollOffsetChange = onScrollOffsetChange
            self.onLanguageOverlayAnchorChange = onLanguageOverlayAnchorChange
            self.onShowFunctionHelp = onShowFunctionHelp
            self.onShowSignatureHelp = onShowSignatureHelp
            self.onGoToDefinition = onGoToDefinition
            self.onFindReferences = onFindReferences
            self.onRenameSymbol = onRenameSymbol
            self.onShowCodeActions = onShowCodeActions
            self.isPackageDropTargeted = isPackageDropTargeted
        }

        func textView(_ textView: UITextView, writingToolsIgnoredRangesInEnclosingRange enclosingRange: NSRange) -> [NSValue] {
            WritingToolsRanges.ignored(
                in: enclosingRange,
                prose: proseRanges.map(\.range),
                proseIsCurrent: proseRangesAreCurrent
            )
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText replacement: String) -> Bool {
            // A text the host changed is applied as an edit of its own (see
            // `replaceTextUndoably`); it is neither typing nor the user's.
            guard !isApplyingHighlighting else { return true }
            onEditorInteraction()
            guard !isApplyingPairEdit, !isApplyingAutocorrectionEdit,
                  textView.isEditable, textView.markedTextRange == nil else { return true }
            let text = textView.text ?? ""
            // Undo and redo must land exactly as recorded; pairing, indenting
            // or autocorrecting them would restore a different text than the
            // one undone.
            if let undoManager = textView.undoManager,
               undoManager.isUndoing || undoManager.isRedoing {
                trackProseEdit(replacing: range, with: replacement, in: text)
                return true
            }
            let selectedRange = textView.selectedRange

            if replacement == "\n",
               range == selectedRange,
               let indentationEdit = SourceEditorSmartIndentation.editForNewline(
                in: text,
                selectedRange: selectedRange
               ),
               let start = textView.position(
                from: textView.beginningOfDocument,
                offset: indentationEdit.replacementRange.location
               ),
               let end = textView.position(
                from: start,
                offset: indentationEdit.replacementRange.length
               ),
               let textRange = textView.textRange(from: start, to: end) {
                trackProseEdit(
                    replacing: indentationEdit.replacementRange,
                    with: indentationEdit.replacementText,
                    in: text
                )
                isApplyingPairEdit = true
                textView.replace(textRange, withText: indentationEdit.replacementText)
                textView.selectedRange = indentationEdit.selectedRange
                isApplyingPairEdit = false
                textViewDidChange(textView)
                return false
            }

            if let autocorrectionEdit = autocorrectionEdit(
                forTyping: replacement,
                in: text,
                affectedRange: range,
                selectedRange: selectedRange
            ),
               let start = textView.position(
                from: textView.beginningOfDocument,
                offset: autocorrectionEdit.replacementRange.location
               ),
               let end = textView.position(
                from: start,
                offset: autocorrectionEdit.replacementRange.length
               ),
               let textRange = textView.textRange(from: start, to: end) {
                trackProseEdit(
                    replacing: autocorrectionEdit.replacementRange,
                    with: autocorrectionEdit.replacementText,
                    in: text
                )
                isApplyingAutocorrectionEdit = true
                textView.replace(textRange, withText: autocorrectionEdit.replacementText)
                textView.selectedRange = autocorrectionEdit.selectedRange
                isApplyingAutocorrectionEdit = false
                textViewDidChange(textView)
                return false
            }

            let pairEdit: SourceEditorTextEdit?
            if replacement.isEmpty,
               selectedRange.length == 0,
               selectedRange.location > 0,
               range == NSRange(location: selectedRange.location - 1, length: 1) {
                // Plain backspace at a caret.
                pairEdit = SourceEditorBracketPairing.editForBackspace(in: text, selectedRange: selectedRange)
            } else if range == selectedRange {
                // Plain typing at the live selection.
                pairEdit = SourceEditorBracketPairing.edit(forTyping: replacement, in: text, selectedRange: selectedRange)
            } else {
                pairEdit = nil
            }
            guard let pairEdit else {
                trackProseEdit(replacing: range, with: replacement, in: text)
                return true
            }

            if pairEdit.isCaretMoveOnly {
                textView.selectedRange = pairEdit.selectedRange
                return false
            }
            guard let start = textView.position(from: textView.beginningOfDocument, offset: pairEdit.replacementRange.location),
                  let end = textView.position(from: start, offset: pairEdit.replacementRange.length),
                  let textRange = textView.textRange(from: start, to: end) else { return true }
            // `replace` goes through the system input pipeline (undo included);
            // the flag stops the nested shouldChangeText callback from re-pairing
            // and holds the textViewDidChange report until the caret is placed
            // inside the pair — the language pipeline reuses the selection
            // captured with the text change for its post-sync signature-help
            // request, so reporting the caret after the inserted closer would
            // kill the parameter tooltip.
            isApplyingPairEdit = true
            trackProseEdit(
                replacing: pairEdit.replacementRange,
                with: pairEdit.replacementText,
                in: text
            )
            textView.replace(textRange, withText: pairEdit.replacementText)
            textView.selectedRange = pairEdit.selectedRange
            isApplyingPairEdit = false
            textViewDidChange(textView)
            return false
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isApplyingHighlighting, !isApplyingPairEdit, !isApplyingAutocorrectionEdit else { return }
            let nextText = textView.text ?? ""
            let nextLength = (nextText as NSString).length
            if nextLength != autocorrectionTextLength {
                proseRanges = []
                autocorrectionProseRanges = []
                autocorrectionTextLength = nextLength
            }
            let range = textView.selectedRange
            scheduleRepaint(in: textView)
            sendTextChange(nextText, selectedRange: range)
            updateLanguageOverlayAnchor(in: textView)
        }

        func updateProseRanges(
            _ ranges: [TypstProseRange],
            isCurrent: Bool,
            representedText: String
        ) {
            proseRangesAreCurrent = isCurrent
            guard isCurrent else {
                let nativeText = textView?.text
                let nativeEditIsPending = nativeText.map { nativeTextAwaitingBinding == $0 } ?? false
                if let nativeText, nativeText != representedText, !nativeEditIsPending {
                    proseRanges = []
                    autocorrectionProseRanges = []
                    autocorrectionTextLength = (representedText as NSString).length
                }
                return
            }
            proseRanges = ranges
            autocorrectionProseRanges = ranges
            autocorrectionTextLength = (representedText as NSString).length
        }

        private func autocorrectionEdit(
            forTyping replacement: String,
            in text: String,
            affectedRange: NSRange,
            selectedRange: NSRange
        ) -> SourceEditorTextEdit? {
            guard spellCheckingEnabled,
                  autocorrectionTextLength == (text as NSString).length,
                  let candidate = SourceEditorAutocorrection.candidate(
                    forTyping: replacement,
                    in: text,
                    affectedRange: affectedRange,
                    selectedRange: selectedRange,
                    proseRanges: autocorrectionProseRanges
                  )
            else { return nil }

            let language = Locale.preferredLanguages.first ?? "en-US"
            let wordRange = NSRange(location: 0, length: (candidate.word as NSString).length)
            let misspelled = spellChecker.rangeOfMisspelledWord(
                in: candidate.word,
                range: wordRange,
                startingAt: 0,
                wrap: false,
                language: language
            )
            guard NSEqualRanges(misspelled, wordRange),
                  let correction = spellChecker.guesses(
                    forWordRange: wordRange,
                    in: candidate.word,
                    language: language
                  )?.first,
                  !correction.isEmpty,
                  correction != candidate.word
            else { return nil }

            let replacementText = correction + replacement
            return SourceEditorTextEdit(
                replacementRange: candidate.range,
                replacementText: replacementText,
                selectedRange: NSRange(
                    location: candidate.range.location + (replacementText as NSString).length,
                    length: 0
                )
            )
        }

        private func trackProseEdit(replacing range: NSRange, with replacement: String, in text: String) {
            let textLength = (text as NSString).length
            guard range.location != NSNotFound,
                  range.location >= 0,
                  NSMaxRange(range) <= textLength,
                  autocorrectionTextLength == textLength
            else {
                proseRanges = []
                autocorrectionProseRanges = []
                autocorrectionTextLength = max(0, textLength - max(0, range.length)) + (replacement as NSString).length
                return
            }
            let nextLength = textLength - range.length + (replacement as NSString).length
            guard SourceEditorAutocorrection.preservesSemanticClassification(
                replacing: range,
                with: replacement,
                in: text
            ) else {
                proseRanges = []
                autocorrectionProseRanges = []
                autocorrectionTextLength = nextLength
                return
            }
            let updatedRanges = SourceEditorAutocorrection.updating(
                autocorrectionProseRanges,
                replacing: range,
                with: replacement,
                textLength: textLength
            )
            proseRanges = updatedRanges
            proseRangesAreCurrent = false
            autocorrectionProseRanges = updatedRanges
            autocorrectionTextLength = nextLength
        }

        func focusIfNeeded(_ focusRequest: Int, textView: UITextView) {
            guard focusRequest != lastFocusRequest else { return }
            lastFocusRequest = focusRequest
            focus(textView, remainingAttempts: 4)
        }

        func toggleCommentIfNeeded(_ commentToggleRequest: Int, in textView: UITextView) {
            guard commentToggleRequest != handledRequests.commentToggle else { return }
            handledRequests.commentToggle = commentToggleRequest
            guard textView.isEditable else { return }
            guard let edit = SourceEditorCommentToggle.edit(
                for: textView.text,
                selectedRange: textView.selectedRange
            ) else { return }
            guard let start = textView.position(from: textView.beginningOfDocument, offset: edit.replacementRange.location),
                  let end = textView.position(from: start, offset: edit.replacementRange.length),
                  let textRange = textView.textRange(from: start, to: end)
            else { return }

            textView.replace(textRange, withText: edit.replacementText)
            textView.selectedRange = edit.selectedRange
            textView.scrollRangeToVisible(edit.selectedRange)
            updateLanguageOverlayAnchor(in: textView)
        }

        func insertSnippetIfNeeded(_ request: EditorSnippetInsertion?, in textView: UITextView) {
            guard let request, request.token != handledRequests.snippetToken else { return }
            handledRequests.snippetToken = request.token
            guard textView.isEditable else { return }
            let selectedRange = textView.selectedRange
            let selectedText = (textView.text as NSString).substring(with: selectedRange)
            let resolved = SourceEditorDropSnippet.resolveInsertion(
                request.template,
                fallback: request.fallback,
                selectedText: selectedText
            )
            guard let start = textView.position(from: textView.beginningOfDocument, offset: selectedRange.location),
                  let end = textView.position(from: start, offset: selectedRange.length),
                  let textRange = textView.textRange(from: start, to: end)
            else { return }

            // replace(_:withText:) registers the edit with the text view's undo
            // manager and fires textViewDidChange to sync the binding.
            textView.replace(textRange, withText: resolved.text)
            let newSelection = NSRange(
                location: selectedRange.location + resolved.selectionLocation,
                length: resolved.selectionLength
            )
            textView.selectedRange = newSelection
            textView.scrollRangeToVisible(newSelection)
            updateLanguageOverlayAnchor(in: textView)
        }

        func applyTextReplacementIfNeeded(_ request: EditorTextReplacement?, in textView: UITextView) {
            guard let request, request.token != handledRequests.textReplacementToken else { return }
            handledRequests.textReplacementToken = request.token
            guard textView.isEditable else { return }
            let length = (textView.text as NSString).length
            let location = min(max(0, request.edit.replacementRange.location), length)
            let range = NSRange(
                location: location,
                length: min(max(0, request.edit.replacementRange.length), length - location)
            )
            guard let start = textView.position(from: textView.beginningOfDocument, offset: range.location),
                  let end = textView.position(from: start, offset: range.length),
                  let textRange = textView.textRange(from: start, to: end) else { return }
            textView.replace(textRange, withText: request.edit.replacementText)
            let nextLength = length - range.length + (request.edit.replacementText as NSString).length
            let selectionLocation = min(max(0, request.edit.selectedRange.location), nextLength)
            textView.selectedRange = NSRange(
                location: selectionLocation,
                length: min(max(0, request.edit.selectedRange.length), nextLength - selectionLocation)
            )
            textView.scrollRangeToVisible(textView.selectedRange)
            updateLanguageOverlayAnchor(in: textView)
        }

        func textView(
            _ textView: UITextView,
            editMenuForTextIn range: NSRange,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            let location = range.length > 0 ? range.location : textView.selectedRange.location
            let actionRange = range.length > 0
                ? range
                : NSRange(location: location, length: 0)
            let actionAnchor = navigationAnchor(for: actionRange, in: textView)
            let quickActions = UIAction(title: "Quick Actions…", image: UIImage(systemName: "lightbulb")) { [weak self] _ in
                self?.onShowCodeActions(actionRange, actionAnchor)
            }
            // Touch's way to what ⌘-click does with a pointer.
            let showInPreview = UIAction(title: "Show in Preview", image: UIImage(systemName: "scope")) { [weak self] _ in
                self?.onRevealInPreview(location)
            }
            let text = textView.text ?? ""
            guard let symbolRange = SourceEditorSymbol.range(in: text, at: location) else {
                return UIMenu(children: [quickActions, showInPreview, UIMenu(options: .displayInline, children: suggestedActions)])
            }
            let anchor = navigationAnchor(for: symbolRange, in: textView)
            var children: [UIMenuElement] = [quickActions]
            if let helpRange = SourceEditorSymbol.helpRange(in: text, at: location, isProse: isProseLocation(location)) {
                let helpAnchor = navigationAnchor(for: helpRange, in: textView)
                children.append(UIAction(title: "Show Function Help", image: UIImage(systemName: "questionmark.circle")) { [weak self] _ in
                    self?.onShowFunctionHelp(helpRange, helpAnchor)
                })
                children.append(UIAction(title: "Show Signature Help", image: UIImage(systemName: "function")) { [weak self] _ in
                    self?.onShowSignatureHelp(helpRange, helpAnchor)
                })
            }
            let definition = UIAction(title: "Go to Definition", image: UIImage(systemName: "arrow.turn.down.right")) { [weak self] _ in
                self?.onGoToDefinition(symbolRange, anchor)
            }
            let references = UIAction(title: "Find References", image: UIImage(systemName: "list.bullet.rectangle")) { [weak self] _ in
                self?.onFindReferences(symbolRange, anchor)
            }
            let rename = UIAction(title: "Rename Symbol…", image: UIImage(systemName: "pencil")) { [weak self] _ in
                self?.onRenameSymbol(symbolRange, anchor)
            }
            children += [definition, showInPreview, rename, references, UIMenu(options: .displayInline, children: suggestedActions)]
            return UIMenu(children: children)
        }

        private func isProseLocation(_ location: Int) -> Bool {
            proseRanges.contains { NSLocationInRange(location, $0.range) }
        }

        private func focus(_ textView: UITextView, remainingAttempts: Int) {
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, let textView else { return }
                guard textView.window != nil else {
                    if remainingAttempts > 0 {
                        self.focus(textView, remainingAttempts: remainingAttempts - 1)
                    }
                    return
                }
                textView.becomeFirstResponder()
                if ScreenshotMode.isOn {
                    // A screenshot waits for the screen to stand still.
                    textView.interactions.lazy.compactMap { $0 as? UITextSelectionDisplayInteraction }
                        .first?.cursorView.isBlinking = false
                }
            }
        }

        #if os(iOS)
        private var sketchKeyboard: SketchKeyboard?

        /// Swaps the keyboard for the sketch pad, or back.
        func updateSketchKeyboard(_ keyboard: SketchKeyboard?, in textView: UITextView) {
            let wasShowing = sketchKeyboard != nil
            sketchKeyboard = keyboard
            guard wasShowing != (keyboard != nil) else { return }
            textView.inputView = keyboard.map { keyboard in
                SketchKeyboardInputView(
                    keyboard: keyboard,
                    onDelete: { [weak textView] in textView?.deleteBackward() },
                    onSpace: { [weak textView] in textView?.insertText(" ") }
                )
            }
            if textView.isFirstResponder {
                textView.reloadInputViews()
            } else if keyboard != nil {
                focus(textView, remainingAttempts: 10)
            }
        }

        /// The pad goes when the editor does, so that the next tap in the
        /// source brings up the keyboard.
        func textViewDidEndEditing(_ textView: UITextView) {
            guard let sketchKeyboard else { return }
            // Not in the middle of the view update that may have ended it.
            DispatchQueue.main.async { sketchKeyboard.onDismiss() }
        }
        #endif

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isApplyingHighlighting else { return }
            let range = textView.selectedRange
            sendSelectionChange(range)
            updateLanguageOverlayAnchor(in: textView)
            (textView as? PackageTextView)?.rebuildDiagnosticDecorations()
        }

        private func sendTextChange(_ nextText: String, selectedRange range: NSRange) {
            nativeTextAwaitingBinding = nextText
            lastSentSelection = range
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.text = nextText
                self.onTextChange(nextText, range)
            }
        }

        func shouldKeepNativeText(_ nativeText: String, representedText: String) -> Bool {
            nativeTextAwaitingBinding == nativeText && representedText != nativeText
        }

        func markRepresentedTextSynced(_ representedText: String) {
            if nativeTextAwaitingBinding == representedText {
                nativeTextAwaitingBinding = nil
            }
        }

        private func sendSelectionChange(_ range: NSRange) {
            guard !NSEqualRanges(lastSentSelection, range) else { return }
            lastSentSelection = range
            DispatchQueue.main.async { [weak self] in
                self?.onSelectionChange(range)
            }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            onScrollOffsetChange(scrollView.contentOffset.y)
            if let textView = scrollView as? UITextView {
                updateLanguageOverlayAnchor(in: textView)
            }
            if !isRestoringScroll {
                let extent = Self.verticalScrollExtent(of: scrollView)
                let fraction = extent.length > 0
                    ? Double(min(1, max(0, (scrollView.contentOffset.y - extent.top) / extent.length)))
                    : 0
                onScrollFractionChange?(fraction)
            }
            // Only a finger moves the preview along: the view also scrolls
            // to restore a position, to settle its layout, to follow the
            // keyboard.
            if scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating,
               let scrollSync, !scrollSync.isFollowing {
                scrollSync.editorDidScroll()
            }
        }

        /// The content offsets the view can rest at, top to bottom. The editor
        /// manages its own top inset (see `PackageTextView.init`), so the top of
        /// the document sits at `-contentInset.top`, not zero: an offset of zero
        /// leaves the first lines under the toolbar.
        private static func verticalScrollExtent(of scrollView: UIScrollView) -> (top: CGFloat, length: CGFloat) {
            let inset = scrollView.adjustedContentInset
            let top = -inset.top
            let bottom = scrollView.contentSize.height - scrollView.bounds.height + inset.bottom
            return (top, max(0, bottom - top))
        }

        func restoreScrollIfNeeded(_ request: SourceEditorScrollRestore?, in textView: UITextView) {
            guard let request, request.token != lastScrollRestoreToken else { return }
            lastScrollRestoreToken = request.token
            isRestoringScroll = true
            if request.revealSelection {
                revealLeadsScrollSync = scrollSync?.editorNavigationLeads ?? false
                revealSelection(request.selection ?? NSRange(location: 0, length: 0), in: textView)
            } else {
                applyRestoreScroll(fraction: min(1, max(0, request.fraction)), selection: request.selection, in: textView, attemptsRemaining: 4, previousMaxScroll: -1)
            }
        }

        /// Restores the vertical scroll to `fraction` of the *settled* scrollable
        /// range. UITextView reports an estimated (often inflated) `contentSize`
        /// before it finishes laying out a freshly set string; multiplying a
        /// saved fraction by that estimate overshoots past the real content and
        /// leaves the viewport blank with all the text scrolled above it. We
        /// force layout, clamp to the measured range, and re-measure on later
        /// passes until the content height stabilizes.
        private func applyRestoreScroll(
            fraction: Double,
            selection: NSRange?,
            in textView: UITextView,
            attemptsRemaining: Int,
            previousMaxScroll: CGFloat
        ) {
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, let textView else { return }
                textView.layoutIfNeeded()
                if let selection {
                    let length = (textView.text as NSString).length
                    let location = min(max(0, selection.location), length)
                    let len = min(selection.length, max(0, length - location))
                    textView.selectedRange = NSRange(location: location, length: len)
                }
                let extent = Self.verticalScrollExtent(of: textView)
                let maxScroll = extent.length
                let target = extent.top + min(maxScroll, max(0, maxScroll * CGFloat(fraction)))
                textView.setContentOffset(CGPoint(x: 0, y: target), animated: false)
                if attemptsRemaining > 0, abs(maxScroll - previousMaxScroll) > 0.5 {
                    self.applyRestoreScroll(
                        fraction: fraction,
                        selection: nil,
                        in: textView,
                        attemptsRemaining: attemptsRemaining - 1,
                        previousMaxScroll: maxScroll
                    )
                } else {
                    DispatchQueue.main.async { self.isRestoringScroll = false }
                }
            }
        }

        /// Selects `requestedRange` and scrolls it into view (centered), used for
        /// "jump to match" navigation. Re-applies across passes until the content
        /// height stabilizes — on a cross-file jump the text view is freshly
        /// mounted and `scrollRangeToVisible` against a not-yet-settled
        /// `contentSize` often no-ops, leaving the match off-screen at the top.
        /// Clears `isRestoringScroll` on the final pass.
        private func revealSelection(_ requestedRange: NSRange, in textView: UITextView) {
            applyReveal(requestedRange, in: textView, attemptsRemaining: 4, previousMaxScroll: -1)
        }

        private func applyReveal(_ requestedRange: NSRange, in textView: UITextView, attemptsRemaining: Int, previousMaxScroll: CGFloat) {
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, let textView else { return }
                textView.layoutIfNeeded()
                let length = (textView.text as NSString).length
                let location = min(max(0, requestedRange.location), length)
                let len = min(requestedRange.length, max(0, length - location))
                let range = NSRange(location: location, length: len)
                textView.selectedRange = range
                textView.scrollRangeToVisible(range)
                let extent = Self.verticalScrollExtent(of: textView)
                let maxScroll = extent.length
                // Center the match using the caret rect when layout is ready —
                // in the part of the view the insets leave uncovered.
                if let start = textView.position(from: textView.beginningOfDocument, offset: range.location) {
                    let caret = textView.caretRect(for: start)
                    if caret.midY.isFinite {
                        let inset = textView.adjustedContentInset
                        let centered = caret.midY - (textView.bounds.height + inset.top - inset.bottom) / 2
                        let target = min(extent.top + maxScroll, max(extent.top, centered))
                        textView.setContentOffset(CGPoint(x: textView.contentOffset.x, y: target), animated: false)
                    }
                }
                if attemptsRemaining > 0, abs(maxScroll - previousMaxScroll) > 0.5 {
                    self.applyReveal(range, in: textView, attemptsRemaining: attemptsRemaining - 1, previousMaxScroll: maxScroll)
                } else {
                    DispatchQueue.main.async { self.isRestoringScroll = false }
                    if self.revealLeadsScrollSync {
                        self.scrollSync?.editorDidScroll()
                    }
                }
            }
        }

        func handleCompletionKey(_ action: PackageTextView.CompletionKeyAction) -> Bool {
            guard isCompletionPresented else { return false }
            switch action {
            case .moveDown:
                onCompletionMove(1)
            case .moveUp:
                onCompletionMove(-1)
            case .accept:
                onCompletionAccept()
            case .dismiss:
                onCompletionDismiss()
            }
            return true
        }

        private func updateLanguageOverlayAnchor(in textView: UITextView) {
            // The text/selection delegates fire while the edit transaction is
            // still open — TextKit 2 hasn't absorbed the edit into layout yet, so
            // a caret frame computed here can be lines off. Defer one turn,
            // coalesced, and read the selection live once layout has settled.
            guard !isLanguageOverlayAnchorUpdatePending else { return }
            isLanguageOverlayAnchorUpdatePending = true
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self else { return }
                self.isLanguageOverlayAnchorUpdatePending = false
                guard let textView, let layoutManager = textView.textLayoutManager else { return }
                let textLength = (textView.text as NSString).length
                let caretOffset = min(textView.selectedRange.location, max(0, textLength))
                guard let rect = EditorTextGeometry.caretRect(atCharacterOffset: caretOffset, in: layoutManager) else { return }
                // Container coordinates → content coordinates → viewport coordinates.
                let anchor = CGPoint(
                    x: rect.minX + textView.textContainerInset.left - textView.contentOffset.x,
                    y: rect.maxY + textView.textContainerInset.top - textView.contentOffset.y
                )
                if let last = self.lastLanguageOverlayAnchor, last.distance(to: anchor) <= 0.5 {
                    return
                }
                self.lastLanguageOverlayAnchor = anchor
                self.onLanguageOverlayAnchorChange(anchor)
            }
        }

        private func navigationAnchor(for range: NSRange, in textView: UITextView) -> CGPoint {
            guard let layoutManager = textView.textLayoutManager,
                  let rect = EditorTextGeometry.caretRect(
                    atCharacterOffset: NSMaxRange(range),
                    in: layoutManager
                  ) else {
                return lastLanguageOverlayAnchor ?? CGPoint(x: 12, y: 34)
            }
            return CGPoint(
                x: rect.minX + textView.textContainerInset.left - textView.contentOffset.x,
                y: rect.maxY + textView.textContainerInset.top - textView.contentOffset.y
            )
        }

        func consumeAnnotationChanges(
            diagnostics: [TypstSourceDiagnostic],
            proseRanges: [TypstProseRange],
            spellCheckingEnabled: Bool
        ) -> Bool {
            let changed = renderedDiagnostics != diagnostics ||
                renderedProseRanges != proseRanges ||
                renderedSpellCheckingEnabled != spellCheckingEnabled
            renderedDiagnostics = diagnostics
            renderedProseRanges = proseRanges
            renderedSpellCheckingEnabled = spellCheckingEnabled
            return changed
        }

        func scheduleRepaint(in textView: UITextView, delayNanoseconds: UInt64 = 120_000_000) {
            scheduledRepaintTask?.cancel()
            let snapshot = textView.text ?? ""
            let snapshotSyntax = syntax
            scheduledRepaintTask = Task { @MainActor [weak self, weak textView] in
                do {
                    try await Task.sleep(nanoseconds: delayNanoseconds)
                } catch {
                    return
                }
                // A detached task doesn't inherit this one's cancellation, so
                // pass it on: a superseded pass over a large file stops early
                // instead of running to completion beside its replacement.
                let tokenizing = Task.detached(priority: .userInitiated) {
                    TypstSyntaxHighlighter.tokens(in: snapshot, syntax: snapshotSyntax, checkingCancellation: true)
                }
                let tokens = await withTaskCancellationHandler {
                    await tokenizing.value
                } onCancel: {
                    tokenizing.cancel()
                }
                guard !Task.isCancelled,
                      let self,
                      let textView,
                      textView.markedTextRange == nil,
                      textView.text == snapshot,
                      self.syntax == snapshotSyntax,
                      !self.isApplyingHighlighting
                else { return }
                self.repaintSyntaxOnly(in: textView, tokens: tokens)
            }
        }

        func updateFontSize(_ newSize: Double, in textView: UITextView) {
            let clampedSize = SourceEditorFont.clamped(newSize)
            if abs(clampedSize - fontSize) > 0.01 {
                DispatchQueue.main.async { [weak self] in
                    guard let self, abs(self.fontSize - clampedSize) > 0.01 else { return }
                    self.fontSize = clampedSize
                }
            }
            guard abs(appliedFontSize - clampedSize) > 0.01 else { return }
            applyHighlighting(to: textView, text: textView.text)
        }

        func font() -> UIFont {
            SourceEditorFont.regular(size: fontSize)
        }

        fileprivate func repaintSyntaxOnly(in textView: UITextView) {
            let size = appliedFontSize > 0 ? appliedFontSize : fontSize
            let font = SourceEditorFont.regular(size: size)
            TypstSyntaxHighlighter.applyTokenStyling(to: textView, text: textView.text, font: font, syntax: syntax)
            applyDiagnosticsAndSpelling(to: textView)
        }

        private func repaintSyntaxOnly(in textView: UITextView, tokens: [TypstSyntaxToken]) {
            let size = appliedFontSize > 0 ? appliedFontSize : fontSize
            let font = SourceEditorFont.regular(size: size)
            TypstSyntaxHighlighter.applyTokenStyling(to: textView, tokens: tokens, font: font)
            applyDiagnosticsAndSpelling(to: textView)
        }

        func applyHighlighting(to textView: UITextView, text: String) {
            isApplyingHighlighting = true
            defer { isApplyingHighlighting = false }

            let selectedRange = textView.selectedRange
            let font = font()
            appliedFontSize = Double(font.pointSize)
            textView.font = font
            textView.typingAttributes = TypstSyntaxHighlighter.baseAttributes(font: font)

            if textView.text != text {
                if !proseRangesAreCurrent {
                    proseRanges = []
                }
                autocorrectionProseRanges = proseRangesAreCurrent ? proseRanges : []
                autocorrectionTextLength = (text as NSString).length
                if !hasLoadedInitialText || !replaceTextUndoably(in: textView, with: text) {
                    textView.attributedText = NSAttributedString(
                        string: text,
                        attributes: TypstSyntaxHighlighter.baseAttributes(font: font)
                    )
                }
            }
            hasLoadedInitialText = true

            TypstSyntaxHighlighter.applyTokenStyling(to: textView, text: text, font: font, syntax: syntax)
            applyDiagnosticsAndSpelling(to: textView)
            let textLength = (textView.text as NSString).length
            textView.selectedRange = NSRange(
                location: min(selectedRange.location, textLength),
                length: min(selectedRange.length, max(0, textLength - min(selectedRange.location, textLength)))
            )
        }

        /// Puts a text the host changed — an accepted completion, a replace, a
        /// reload — into the view as one ordinary edit. Assigning
        /// `attributedText` instead throws away the undo history and lays the
        /// whole document out again. Returns false, having changed nothing,
        /// when the edit can't be expressed in the view's own positions.
        private func replaceTextUndoably(in textView: UITextView, with text: String) -> Bool {
            guard textView.isEditable,
                  let edit = SourceEditorTextDiff.minimalEdit(from: textView.text ?? "", to: text),
                  let start = textView.position(from: textView.beginningOfDocument, offset: edit.range.location),
                  let end = textView.position(from: start, offset: edit.range.length),
                  let textRange = textView.textRange(from: start, to: end)
            else { return false }
            // `isApplyingHighlighting` is set by the caller, so the delegate
            // neither re-pairs this nor reports it back as typing.
            textView.replace(textRange, withText: edit.replacement)
            return textView.text == text
        }

        private func applyFontOnly(to textView: UITextView, size: Double) {
            let font = SourceEditorFont.regular(size: size)
            appliedFontSize = Double(font.pointSize)
            textView.font = font
            textView.typingAttributes = TypstSyntaxHighlighter.baseAttributes(font: font)

            guard textView.textStorage.length > 0 else { return }
            textView.textStorage.beginEditing()
            textView.textStorage.addAttribute(.font, value: font, range: NSRange(location: 0, length: textView.textStorage.length))
            textView.textStorage.endEditing()
            applyDiagnosticsAndSpelling(to: textView)
        }

        private func applyDiagnosticsAndSpelling(to textView: UITextView) {
            guard let layoutManager = textView.textLayoutManager, textView.textStorage.length > 0 else { return }
            // Underlines are display-only decorations, so they live in TextKit 2's
            // rendering attributes, mirroring macOS — they never touch the text
            // storage, so typing can't inherit an underline and rehighlighting
            // doesn't churn the storage.
            let documentRange = layoutManager.documentRange
            layoutManager.removeRenderingAttribute(.underlineStyle, for: documentRange)
            layoutManager.removeRenderingAttribute(.underlineColor, for: documentRange)

            func addUnderline(_ style: Int, color: UIColor, range: NSRange) {
                guard let textRange = EditorTextGeometry.textRange(forCharacterRange: range, in: layoutManager) else { return }
                layoutManager.addRenderingAttribute(.underlineStyle, value: style, for: textRange)
                layoutManager.addRenderingAttribute(.underlineColor, value: color, for: textRange)
            }

            if spellCheckingEnabled {
                // Read once: `text` bridges the whole storage to a fresh
                // String on every access, and this loop runs per misspelling.
                let text = textView.text ?? ""
                for proseRange in proseRanges where NSMaxRange(proseRange.range) <= textView.textStorage.length {
                    let rangeEnd = NSMaxRange(proseRange.range)
                    var searchLocation = proseRange.range.location
                    while searchLocation < rangeEnd {
                        let misspelled = spellChecker.rangeOfMisspelledWord(
                            in: text,
                            range: proseRange.range,
                            startingAt: searchLocation,
                            wrap: false,
                            language: ""
                        )
                        guard misspelled.location != NSNotFound,
                              misspelled.location >= proseRange.range.location,
                              NSMaxRange(misspelled) <= rangeEnd
                        else { break }
                        // Match the macOS native spelling squiggle's look (UIKit
                        // has no spelling-state attribute): red dotted underline.
                        addUnderline(
                            NSUnderlineStyle.patternDot.rawValue | NSUnderlineStyle.single.rawValue,
                            color: .systemRed,
                            range: misspelled
                        )
                        let nextLocation = NSMaxRange(misspelled)
                        guard nextLocation > searchLocation else { break }
                        searchLocation = nextLocation
                    }
                }
            }

            // Underline only for a real span (>1 char); point diagnostics get a
            // triangle marker in `rebuildDiagnosticDecorations` instead.
            for diagnostic in diagnostics where diagnostic.range.length > 1 && NSMaxRange(diagnostic.range) <= textView.textStorage.length {
                addUnderline(
                    NSUnderlineStyle.patternDot.rawValue | NSUnderlineStyle.thick.rawValue,
                    color: diagnostic.severity == .error ? .systemRed : .systemYellow,
                    range: diagnostic.range
                )
            }
        }

        func textDroppableView(_ textDroppableView: UIView & UITextDroppable, proposalForDrop drop: UITextDropRequest) -> UITextDropProposal {
            // Only plain text gets this far (see `canInsertPackagePath`), and
            // the text view inserts that itself. It is an ordinary text drag —
            // often the user's own selection — so the package drop ring, which
            // says "a reference will be inserted here", stays off; it belongs
            // to the drop interaction below.
            guard canInsertPackagePath(from: drop) else {
                return UITextDropProposal(operation: .cancel)
            }

            if let textView = textDroppableView as? UITextView {
                updateInsertionPoint(at: drop.dropPosition, in: textView)
            }
            let proposal = UITextDropProposal(operation: .copy)
            proposal.dropAction = .insert
            return proposal
        }

        // No `willPerformDrop`: the proposal above has the text view insert the
        // dragged text, so also turning that text into a snippet here (it used
        // to, when the text happened to name a package file) inserted both.

        private func canInsertPackagePath(from drop: UITextDropRequest) -> Bool {
            // The dedicated UIDropInteraction handles image / file / package
            // drags. Let the text view perform its own drop only for content
            // that is none of those — otherwise the snippet and the dragged
            // path both get inserted.
            drop.dropSession.items.allSatisfy { item in
                let provider = item.itemProvider
                return !provider.hasItemConformingToTypeIdentifier(UTType.typesetPackageFileDrag.identifier)
                    && !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                    && Self.imageTypeIdentifier(for: provider) == nil
                    && !provider.hasItemConformingToTypeIdentifier(UTType.typesetEquation.identifier)
                    && !provider.hasItemConformingToTypeIdentifier(UTType.pdf.identifier)
            }
        }

        private enum LoadedDropItem: Sendable {
            case equation(EquationCode)
            case packagePath(String)
            case externalFile(URL)
            /// Dropped image data this class wrote to a temporary file of its
            /// own, to be deleted once it has been imported.
            case temporaryFile(URL)

            var path: String {
                switch self {
                case .equation:
                    return ""
                case .packagePath(let path):
                    return path
                case .externalFile(let url), .temporaryFile(let url):
                    return url.path
                }
            }
        }

        private func loadPackageDrop(from provider: NSItemProvider, completion: @escaping @Sendable (LoadedDropItem?) -> Void) {
            if provider.hasItemConformingToTypeIdentifier(UTType.typesetPackageFileDrag.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.typesetPackageFileDrag.identifier) { data, _ in
                    let item = data.flatMap { try? JSONDecoder().decode(PackageFileDragItem.self, from: $0) }
                    if let path = item?.path {
                        completion(.packagePath(path))
                    } else {
                        completion(nil)
                    }
                }
                return
            }

            // Any other PDF is only a picture of something: nothing is done
            // with one, but which it is can't be told before it is here.
            if let type = [UTType.typesetEquation, .pdf].first(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) }),
               !provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) || type == .typesetEquation {
                provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                    completion(data.flatMap { EquationTransfer.code(in: $0, of: type) }.map { .equation($0) })
                }
                return
            }

            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                _ = provider.loadObject(ofClass: URL.self) { url, error in
                    if error != nil {
                        completion(nil)
                        return
                    }

                    if let url {
                        completion(.externalFile(url))
                    } else {
                        completion(nil)
                    }
                }
                return
            }

            if let imageTypeIdentifier = Self.imageTypeIdentifier(for: provider) {
                provider.loadDataRepresentation(forTypeIdentifier: imageTypeIdentifier) { data, _ in
                    if imageTypeIdentifier == UTType.svg.identifier, let code = data.flatMap({ EquationCode(svg: $0) }) {
                        completion(.equation(code))
                        return
                    }
                    guard let data,
                          let url = Self.writeDroppedImageToTempFile(data: data, typeIdentifier: imageTypeIdentifier) else {
                        completion(nil)
                        return
                    }
                    completion(.temporaryFile(url))
                }
                return
            }

            guard provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) else {
                completion(nil)
                return
            }

            provider.loadDataRepresentation(forTypeIdentifier: UTType.plainText.identifier) { data, _ in
                let path = data.flatMap { String(data: $0, encoding: .utf8) }
                if let path {
                    completion(.packagePath(path))
                } else {
                    completion(nil)
                }
            }
        }

        /// First registered type identifier that is an image format Typst can
        /// render. TIFF is skipped — Typst doesn't render it.
        private static func imageTypeIdentifier(for provider: NSItemProvider) -> String? {
            for identifier in provider.registeredTypeIdentifiers {
                guard let type = UTType(identifier),
                      type.conforms(to: .image),
                      type != .tiff else { continue }
                return identifier
            }
            return nil
        }

        nonisolated private static func writeDroppedImageToTempFile(data: Data, typeIdentifier: String) -> URL? {
            let fileExtension = UTType(typeIdentifier)?.preferredFilenameExtension ?? "png"
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("TypesetDroppedImages", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            let url = directory.appendingPathComponent("Dropped Image.\(fileExtension)")
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: url)
                return url
            } catch {
                sourceDropLogger.error("iOS failed to write dropped image: \(String(describing: error), privacy: .public)")
                return nil
            }
        }

        // MARK: - UIDropInteractionDelegate (image / file / package drops)
        //
        // `UITextDropDelegate` always makes the text view insert the dragged
        // item's own text representation (e.g. a file's path), so routing
        // snippet-producing drops through it double-inserts. Image, file-URL,
        // and package drags are therefore handled here instead, where the
        // insertion is fully custom; `canInsertPackagePath` above rejects the
        // same sessions so the text view doesn't also act on them. Plain text
        // is left to the text view's default drop handling.

        func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
            canImportSession(session)
        }

        func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
            let canImport = canImportSession(session)
            setPackageDropTargeted(canImport)
            return UIDropProposal(operation: canImport ? .copy : .cancel)
        }

        // The ring has to come down however the drag leaves — out of the
        // editor, cancelled, or dropped — or it stays lit over the text.
        func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: UIDropSession) {
            setPackageDropTargeted(false)
        }

        func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: UIDropSession) {
            setPackageDropTargeted(false)
        }

        private func setPackageDropTargeted(_ isTargeted: Bool) {
            guard isPackageDropTargeted.wrappedValue != isTargeted else { return }
            isPackageDropTargeted.wrappedValue = isTargeted
        }

        func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
            setPackageDropTargeted(false)
            guard let textView = interaction.view as? UITextView else { return }
            let dropPoint = session.location(in: textView)
            for item in session.items {
                loadPackageDrop(from: item.itemProvider) { [weak self, weak textView] dropItem in
                    guard let dropItem else {
                        return
                    }
                    Task { @MainActor in
                        guard let self, let textView else { return }
                        let position = textView.closestPosition(to: dropPoint)
                        guard let snippet = self.snippet(for: dropItem, at: position, in: textView) else {
                            return
                        }
                        if let position {
                            self.insertSnippet(snippet, at: position, in: textView)
                        } else {
                            textView.insertText(snippet)
                        }
                    }
                }
            }
        }

        /// True when every dragged item is something the editor imports —
        /// an image, a file URL, or an internal package-file drag.
        private func canImportSession(_ session: UIDropSession) -> Bool {
            guard !session.items.isEmpty else { return false }
            return session.items.allSatisfy { item in
                let provider = item.itemProvider
                return Self.imageTypeIdentifier(for: provider) != nil
                    || provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                    || provider.hasItemConformingToTypeIdentifier(UTType.typesetPackageFileDrag.identifier)
                    || provider.hasItemConformingToTypeIdentifier(UTType.typesetEquation.identifier)
                    || provider.hasItemConformingToTypeIdentifier(UTType.pdf.identifier)
            }
        }

        private func insertSnippet(_ snippet: String, at position: UITextPosition, in textView: UITextView) {
            let offset = textView.offset(from: textView.beginningOfDocument, to: position)
            let range = NSRange(location: max(0, offset), length: 0)
            textView.selectedRange = range
            textView.insertText(snippet)
        }

        private func updateInsertionPoint(at position: UITextPosition, in textView: UITextView) {
            let offset = textView.offset(from: textView.beginningOfDocument, to: position)
            textView.selectedRange = NSRange(location: max(0, offset), length: 0)
        }

        private func snippet(for path: String) -> String? {
            SourceEditorDropSnippet.snippet(
                for: path,
                imagePaths: insertableImagePaths,
                typstPaths: insertableTypstPaths,
                imageTemplate: imageInsertTemplate
            )
        }

        private func snippet(for dropItem: LoadedDropItem, at position: UITextPosition?, in textView: UITextView) -> String? {
            switch dropItem {
            case .equation(let code):
                let range = position.map {
                    NSRange(location: textView.offset(from: textView.beginningOfDocument, to: $0), length: 0)
                }
                return equationInsertion(code, in: textView, replacing: range ?? textView.selectedRange)
            case .packagePath(let path):
                return snippet(for: path)
            case .externalFile(let url):
                return snippetForExternalFile(url)
            case .temporaryFile(let url):
                // The import copies the bytes into the package before it
                // returns; the file and the directory made for it are done.
                defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                return snippetForExternalFile(url)
            }
        }

        fileprivate func equationInsertion(_ code: EquationCode, in textView: UITextView, replacing range: NSRange) -> String {
            EquationTransfer.insertion(code, in: textView.text, replacing: range, syntax: syntax)
        }

        fileprivate func snippetForExternalFile(_ url: URL) -> String? {
            guard let packagePath = onImportExternalFile(url) else {
                return nil
            }
            return SourceEditorDropSnippet.snippetForKnownPackagePath(packagePath, imageTemplate: imageInsertTemplate)
        }

        fileprivate func snippetForPastedImage(data: Data, suggestedName: String) -> String? {
            guard let packagePath = onImportPastedImage(data, suggestedName) else {
                return nil
            }
            return SourceEditorDropSnippet.snippetForKnownPackagePath(packagePath, imageTemplate: imageInsertTemplate)
        }
    }

    final class PackageTextView: UITextView {
        enum CompletionKeyAction {
            case moveDown
            case moveUp
            case accept
            case dismiss
        }

        var onPasteImage: ((Data, String) -> String?)?
        /// An equation from Typeset, as code to put in place of the selection.
        var equationInsertion: ((EquationCode) -> String?)?
        var onPasteExternalFile: ((URL) -> String?)?
        var onCompletionKey: ((CompletionKeyAction) -> Bool)?
        var isCompletionPresented = false
        var onPopoverDismiss: (() -> Void)?
        var isPopoverDismissible = false

        /// Compiler diagnostics rendered inline. UITextView lays out (and
        /// scrolls) text in content-space sublayers, so decorations are overlay
        /// subviews positioned via UITextInput geometry: a faint full-width tint
        /// behind every spanned line, and a coloured message badge on top,
        /// right-aligned at the first spanned line's trailing edge.
        var inlineDiagnostics: [TypstSourceDiagnostic] = [] {
            didSet {
                guard inlineDiagnostics != oldValue else { return }
                rebuildDiagnosticDecorations()
            }
        }
        private var diagnosticHighlightViews: [UIView] = []
        private var diagnosticBadgeViews: [UIView] = []
        private var lastDecorationLayoutWidth: CGFloat = 0

        override init(frame: CGRect, textContainer: NSTextContainer?) {
            super.init(frame: frame, textContainer: textContainer)
            // Manage the top scroll inset ourselves. UIKit's automatic
            // adjustment computes `adjustedContentInset.top` from the
            // safe-area at first layout — but when this view is rebuilt
            // via `.id(selectedPath)` on file switch, SwiftUI sometimes
            // hosts it for a frame with `safeAreaInsets == .zero` before
            // the parent propagates the real value. The automatic
            // mechanism then locks the zero value in and the text scrolls
            // up underneath the toolbar with no top margin. Doing the
            // adjustment by hand re-applies the correct inset on every
            // `safeAreaInsetsDidChange` / `layoutSubviews` pass.
            contentInsetAdjustmentBehavior = .never
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override var canBecomeFirstResponder: Bool {
            true
        }

        override func resignFirstResponder() -> Bool {
            // PDFKit's view tries to take first responder as the preview
            // swaps documents; keep the caret, and the keyboard, here.
            if PreviewDocumentSwap.isInProgress { return false }
            return super.resignFirstResponder()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            applySafeAreaScrollInsets()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            applySafeAreaScrollInsets()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            applySafeAreaScrollInsets()
            // Text reflows when the content width changes (rotation, split view);
            // rebuild then. Otherwise the overlay subviews scroll with the
            // content for free. Re-assert z-order every pass so text fragments
            // added/removed during scroll don't cover the badges or sit behind
            // the highlights.
            if abs(bounds.width - lastDecorationLayoutWidth) > 0.5 {
                lastDecorationLayoutWidth = bounds.width
                rebuildDiagnosticDecorations()
            }
            for highlight in diagnosticHighlightViews { sendSubviewToBack(highlight) }
            for badge in diagnosticBadgeViews { bringSubviewToFront(badge) }
        }

        func rebuildDiagnosticDecorations() {
            for view in diagnosticHighlightViews { view.removeFromSuperview() }
            for view in diagnosticBadgeViews { view.removeFromSuperview() }
            diagnosticHighlightViews.removeAll()
            diagnosticBadgeViews.removeAll()
            guard !inlineDiagnostics.isEmpty, textStorage.length > 0 else { return }

            let contentWidth = bounds.width
            let badgeFont = UIFont.systemFont(ofSize: max(9, (font?.pointSize ?? 12) - 2), weight: .medium)
            let horizontalPadding: CGFloat = 7
            let verticalPadding: CGFloat = 2
            let caretLine = diagnosticCaretLineRange()

            for diagnostic in inlineDiagnostics {
                guard let geometry = diagnosticGeometry(for: diagnostic) else { continue }
                let isError = diagnostic.severity == .error

                let tint = (isError ? UIColor.systemRed : .systemYellow).withAlphaComponent(0.10)
                for lineRect in geometry.lines {
                    let highlight = UIView(frame: lineRect)
                    highlight.backgroundColor = tint
                    highlight.isUserInteractionEnabled = false
                    insertSubview(highlight, at: 0)
                    diagnosticHighlightViews.append(highlight)
                }

                // Point diagnostics (no usable span) get a triangle marker at the
                // foot of the character instead of a one-character underline.
                if diagnostic.range.length <= 1, let charRect = diagnosticPointMarkerRect(for: diagnostic) {
                    let marker = makeDiagnosticTriangle(charRect: charRect, isError: isError)
                    addSubview(marker)
                    diagnosticBadgeViews.append(marker)
                }

                // The diagnostic on the caret's line shows as a callout above the
                // caret instead; keep its highlight but skip the badge.
                if let caretLine, diagnosticIsOnLine(diagnostic, line: caretLine) { continue }

                let label = UILabel()
                label.text = diagnostic.message
                label.font = badgeFont
                label.textColor = isError ? .white : .black
                label.lineBreakMode = .byTruncatingTail
                let measured = label.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
                let maxWidth = max(80, contentWidth * 0.6)
                let fullWidth = measured.width.rounded(.up) + horizontalPadding * 2
                let badgeWidth = min(fullWidth, maxWidth)
                let badgeHeight = measured.height.rounded(.up) + verticalPadding * 2
                let badge = UIView(frame: CGRect(
                    x: contentWidth - textContainerInset.right - badgeWidth,
                    y: geometry.badgeLine.midY - badgeHeight / 2,
                    width: badgeWidth,
                    height: badgeHeight
                ))
                badge.backgroundColor = isError ? UIColor.systemRed : .systemYellow
                badge.layer.cornerRadius = 5
                badge.isUserInteractionEnabled = false
                label.frame = badge.bounds.insetBy(dx: horizontalPadding, dy: verticalPadding)
                label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                badge.addSubview(label)
                if fullWidth > maxWidth {
                    // Full message on pointer hover (iPad) when the badge truncates.
                    badge.isUserInteractionEnabled = true
                    badge.addInteraction(UIToolTipInteraction(defaultToolTip: diagnostic.message))
                }
                addSubview(badge)
                diagnosticBadgeViews.append(badge)
            }
        }

        private func diagnosticCaretLineRange() -> NSRange? {
            let caret = min(max(0, selectedRange.location), textStorage.length)
            return (textStorage.string as NSString).lineRange(for: NSRange(location: caret, length: 0))
        }

        private func diagnosticIsOnLine(_ diagnostic: TypstSourceDiagnostic, line: NSRange) -> Bool {
            guard diagnostic.range.location <= textStorage.length else { return false }
            let string = textStorage.string as NSString
            let safe = NSRange(
                location: diagnostic.range.location,
                length: min(diagnostic.range.length, string.length - diagnostic.range.location)
            )
            return NSIntersectionRange(line, string.lineRange(for: safe)).length > 0
        }

        private func diagnosticPointMarkerRect(for diagnostic: TypstSourceDiagnostic) -> CGRect? {
            let location = diagnostic.range.location
            guard location >= 0, location < textStorage.length,
                  let layoutManager = textLayoutManager,
                  var rect = EditorTextGeometry.boundingRect(
                      forCharacterRange: NSRange(location: location, length: 1),
                      in: layoutManager
                  ) else { return nil }
            rect.origin.x += textContainerInset.left
            rect.origin.y += textContainerInset.top
            guard rect.width.isFinite, rect.height > 0, rect.minY.isFinite else { return nil }
            return rect
        }

        private func makeDiagnosticTriangle(charRect: CGRect, isError: Bool) -> UIView {
            let markerHeight: CGFloat = 5
            let markerHalfWidth: CGFloat = 4.5
            let marker = UIView(frame: CGRect(
                x: charRect.midX - markerHalfWidth,
                y: charRect.maxY - markerHeight,
                width: markerHalfWidth * 2,
                height: markerHeight
            ))
            marker.backgroundColor = .clear
            marker.isUserInteractionEnabled = false
            let triangle = UIBezierPath()
            triangle.move(to: CGPoint(x: markerHalfWidth, y: 0)) // apex (up)
            triangle.addLine(to: CGPoint(x: 0, y: markerHeight))
            triangle.addLine(to: CGPoint(x: markerHalfWidth * 2, y: markerHeight))
            triangle.close()
            let shape = CAShapeLayer()
            shape.path = triangle.cgPath
            shape.fillColor = (isError ? UIColor.systemRed : .systemYellow).cgColor
            marker.layer.addSublayer(shape)
            return marker
        }

        /// Full-width rects for every line the diagnostic spans plus the
        /// badge-anchor line rect, in content coordinates — computed via the
        /// shared TextKit 2 geometry, matching the macOS editor.
        private func diagnosticGeometry(for diagnostic: TypstSourceDiagnostic) -> (lines: [CGRect], badgeLine: CGRect)? {
            guard let layoutManager = textLayoutManager else { return nil }
            let length = textStorage.length
            guard length > 0, diagnostic.range.location >= 0, diagnostic.range.location < length else { return nil }
            let baseLen = min(diagnostic.range.length == 0 ? 1 : diagnostic.range.length, length - diagnostic.range.location)
            let charRange = NSRange(location: diagnostic.range.location, length: baseLen)

            // Expand to the full source line(s), minus the trailing terminator, so a
            // wrapped line tints all of its visual lines.
            let string = textStorage.string as NSString
            var lineStart = 0
            var contentsEnd = 0
            string.getLineStart(&lineStart, end: nil, contentsEnd: &contentsEnd, for: charRange)
            let highlightRange = contentsEnd > lineStart
                ? NSRange(location: lineStart, length: contentsEnd - lineStart)
                : charRange

            let frames = EditorTextGeometry.visualLineFrames(forCharacterRange: highlightRange, in: layoutManager)
                .map { $0.offsetBy(dx: textContainerInset.left, dy: textContainerInset.top) }
                .filter { $0.height > 0 && $0.minY.isFinite && $0.width.isFinite }
            guard !frames.isEmpty else { return nil }
            var lines: [CGRect] = []
            for frame in frames where !lines.contains(where: { abs($0.minY - frame.minY) < 1 }) {
                lines.append(CGRect(x: 0, y: frame.minY, width: bounds.width, height: frame.height))
            }
            // Badge on the last (bottom-most) visual line.
            guard let badgeLine = frames.max(by: { $0.minY < $1.minY }) else { return nil }
            return (lines, badgeLine)
        }

        private func applySafeAreaScrollInsets() {
            // Vertical corner adaptation grows the top inset to clear system
            // UI in the top corners — the windowed-app controls, once
            // distraction-free hides the navigation bar that otherwise holds
            // them — so the first line starts below it.
            let desiredTop = edgeInsets(for: .safeArea(cornerAdaptation: .vertical)).top
            let desiredBottom = safeAreaInsets.bottom

            if abs(contentInset.top - desiredTop) > 0.5 ||
                abs(contentInset.bottom - desiredBottom) > 0.5 {
                contentInset.top = desiredTop
                contentInset.bottom = desiredBottom
            }

            var indicator = verticalScrollIndicatorInsets
            if abs(indicator.top - desiredTop) > 0.5 ||
                abs(indicator.bottom - desiredBottom) > 0.5 {
                indicator.top = desiredTop
                indicator.bottom = desiredBottom
                verticalScrollIndicatorInsets = indicator
            }
        }

        override var keyCommands: [UIKeyCommand]? {
            guard isCompletionPresented else {
                // Escape sends the help or error popover away. Like the list's
                // keys below, the command exists only while there is one to
                // dismiss — and not mid-composition, where Escape belongs to
                // the input method.
                guard isPopoverDismissible, markedTextRange == nil else { return super.keyCommands }
                let dismiss = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(dismissPopover))
                dismiss.wantsPriorityOverSystemBehavior = true
                return [dismiss] + (super.keyCommands ?? [])
            }
            let commands = [
                UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(moveCompletionDown)),
                UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(moveCompletionUp)),
                UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(acceptCompletion)),
                UIKeyCommand(input: "\t", modifierFlags: [], action: #selector(acceptCompletion)),
                UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(dismissCompletion)),
            ]
            // Since iOS 15 a focused text view's own handling of these keys
            // (move the caret, insert a newline or a tab) beats a key command
            // unless the command asks for priority — without it the list could
            // not be driven from a hardware keyboard at all. They exist only
            // while the list is up (the guard above), so typing is unaffected.
            for command in commands {
                command.wantsPriorityOverSystemBehavior = true
            }
            return commands + (super.keyCommands ?? [])
        }

        @objc private func moveCompletionDown() {
            _ = onCompletionKey?(.moveDown)
        }

        @objc private func moveCompletionUp() {
            _ = onCompletionKey?(.moveUp)
        }

        @objc private func acceptCompletion() {
            _ = onCompletionKey?(.accept)
        }

        @objc private func dismissCompletion() {
            _ = onCompletionKey?(.dismiss)
        }

        @objc private func dismissPopover() {
            onPopoverDismiss?()
        }

        /// A plain-text `UITextView` only offers Paste when the pasteboard
        /// holds text, which hides it for a copied image — the one thing
        /// `paste(_:)` below goes out of its way to import. `hasImages` and
        /// `hasURLs` answer without reading the contents, so asking doesn't
        /// raise the system's paste notice.
        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if action == #selector(paste(_:)), isEditable,
               UIPasteboard.general.hasImages || UIPasteboard.general.hasURLs
                || UIPasteboard.general.contains(pasteboardTypes: EquationTransfer.pictureTypes.map(\.identifier)) {
                return true
            }
            return super.canPerformAction(action, withSender: sender)
        }

        override func paste(_ sender: Any?) {
            // Before images: it may be one as well, with its code inside.
            for type in EquationTransfer.pictureTypes {
                if let data = UIPasteboard.general.data(forPasteboardType: type.identifier),
                   let code = EquationTransfer.code(in: data, of: type),
                   let insertion = equationInsertion?(code) {
                    insertText(insertion)
                    return
                }
            }

            if let image = UIPasteboard.general.image,
               let data = image.pngData(),
               let snippet = onPasteImage?(data, "Pasted Image.png") {
                insertText(snippet)
                return
            }

            if let url = UIPasteboard.general.urls?.first,
               SourceEditorDropSnippet.canCreateSnippet(forFileName: url.lastPathComponent),
               let snippet = onPasteExternalFile?(url) {
                insertText(snippet)
                return
            }

            super.paste(sender)
        }
    }

    struct LineNumberGutter: View {
        var text: String
        var scrollOffset: CGFloat

        private var lineCount: Int {
            // Count line feeds as UTF-16 units: a CRLF pair is one Character
            // that isn't "\n", so counting Characters numbered every line of
            // a Windows-style file 1.
            text.utf16.reduce(into: 1) { count, unit in
                if unit == 0x0A { count += 1 }
            }
        }

        var body: some View {
            ScrollView(.vertical) {
                VStack(alignment: .trailing, spacing: 0) {
                    ForEach(1...lineCount, id: \.self) { line in
                        Text("\(line)")
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 42, height: 20, alignment: .trailing)
                    }
                }
                .padding(.top, 18)
                .padding(.trailing, 6)
                .offset(y: -scrollOffset)
            }
            .scrollDisabled(true)
            .frame(width: 48)
            .background(.quaternary.opacity(0.18))
        }
    }
}

// MARK: - Scrolling with the preview

extension PlatformTextView.Coordinator: ScrollSyncEditor {
    /// Takes up, changes or drops the link to the preview.
    func updateScrollSync(_ sync: EditorScrollSync?) {
        if scrollSync !== sync?.link {
            scrollSync?.detach(editor: self)
            scrollSync = sync?.link
        }
        if let sync {
            sync.link.attach(editor: self, path: sync.path, spansDocument: sync.spansDocument)
        }
    }

    /// The view was sent to a selection from outside (the outline, a search
    /// result). The preview goes along, once the scroll has landed.
    func reportNavigationToScrollSync() {
        guard let scrollSync, scrollSync.editorNavigationLeads else { return }
        DispatchQueue.main.async { [weak self] in
            self?.scrollSync?.editorDidScroll()
        }
    }

    var scrollSyncSourceLength: Int {
        (textView?.text as NSString?)?.length ?? 0
    }

    func scrollSyncSourceOffset() -> Double? {
        guard let textView, let viewport = scrollSyncViewport(of: textView),
              let layoutManager = textView.textLayoutManager,
              let contentManager = layoutManager.textContentManager else { return nil }
        let length = (textView.text as NSString).length
        guard length > 0 else { return 0 }
        let y = viewport.referencePosition - textView.textContainerInset.top
        guard y > 0 else { return 0 }
        guard let fragment = layoutManager.textLayoutFragment(for: CGPoint(x: 0, y: y)) else {
            // Below the last line, or in the top inset.
            return Double(length)
        }
        let start = contentManager.offset(from: layoutManager.documentRange.location, to: fragment.rangeInElement.location)
        let local = y - fragment.layoutFragmentFrame.minY
        let lines = fragment.textLineFragments
        for (index, line) in lines.enumerated() {
            let bounds = line.typographicBounds
            guard local < bounds.maxY || index == lines.count - 1 else { continue }
            // Down a line of text, the source moves on by that line's length.
            let fraction = bounds.height > 0 ? min(1, max(0, (local - bounds.minY) / bounds.height)) : 0
            return Double(start + line.characterRange.location) + Double(fraction) * Double(line.characterRange.length)
        }
        return Double(start)
    }

    func scrollSync(toSourceOffset offset: Double) {
        guard let textView, let viewport = scrollSyncViewport(of: textView),
              let layoutManager = textView.textLayoutManager,
              let contentManager = layoutManager.textContentManager else { return }
        var y = textView.textContainerInset.top
        let length = (textView.text as NSString).length
        if length > 0, offset.isFinite {
            let index = min(max(0, Int(offset.rounded(.down))), length - 1)
            guard let location = contentManager.location(layoutManager.documentRange.location, offsetBy: index) else { return }
            layoutManager.ensureLayout(for: NSTextRange(location: location))
            guard let fragment = layoutManager.textLayoutFragment(for: location) else { return }
            let start = contentManager.offset(from: layoutManager.documentRange.location, to: fragment.rangeInElement.location)
            let lines = fragment.textLineFragments
            y += fragment.layoutFragmentFrame.minY
            for (lineIndex, line) in lines.enumerated() {
                let range = line.characterRange
                guard index - start < NSMaxRange(range) || lineIndex == lines.count - 1 else { continue }
                let fraction = range.length > 0
                    ? min(1, max(0, (offset - Double(start + range.location)) / Double(range.length)))
                    : 0
                y += line.typographicBounds.minY + line.typographicBounds.height * CGFloat(fraction)
                break
            }
        }
        // The very start and end of the text stand for the top and the
        // bottom of the view, margins included: with the preview at its
        // first or last page edge, the editor is at its own.
        if offset <= 0 {
            y = 0
        } else if offset >= Double(length) {
            y = textView.contentSize.height
        }
        let target = CGFloat(viewport.offset(forReferencePosition: y)) - textView.adjustedContentInset.top
        guard abs(target - textView.contentOffset.y) > 0.5 else { return }
        textView.setContentOffset(CGPoint(x: textView.contentOffset.x, y: target), animated: false)
    }

    /// How far the text is scrolled, counting only the part of the view that
    /// the bars and the keyboard leave uncovered.
    private func scrollSyncViewport(of textView: UITextView) -> ScrollSyncViewport? {
        let inset = textView.adjustedContentInset
        let length = textView.bounds.height - inset.top - inset.bottom
        guard length > 0, textView.contentSize.height > 0 else { return nil }
        return ScrollSyncViewport(
            offset: textView.contentOffset.y + inset.top,
            length: length,
            contentLength: textView.contentSize.height
        )
    }
}
#endif
