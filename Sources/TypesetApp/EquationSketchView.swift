// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

#if os(iOS) || os(macOS)
import SwiftUI
import TypesetCore

/// Room to write an equation, or to change one that is written out already. It
/// is read once the pen has rested a moment. The code it is read as can be
/// changed as well, and is then written out in turn.
struct EquationSketchView: View {
    var selection: MathExpression?
    var context: EquationContext
    var onInsert: (DrawnInsertion) -> Void

    private enum Phase {
        case idle
        case reading
        case read(ReadEquation)
        case unreadable
        case unavailable
        /// Typst's word on code that doesn't compile.
        case invalid(String)
    }

    /// What is on the canvas: strokes, and the equation they were before any
    /// were added or taken away, if it was written out.
    private struct Drawing {
        var strokes: [SymbolSketchMatcher.Stroke] = []
        var original: EquationOriginal?
    }

    @State private var drawing = Drawing()
    @State private var isDrawing = false
    @State private var tool = InkTool.pen
    @State private var phase: Phase = .idle
    @State private var reader = EquationReader()
    /// The selected expression can't be written out: it needs something from
    /// the text around it.
    @State private var isOutOfReach = false
    @State private var undoStack: [Drawing] = []
    @State private var redoStack: [Drawing] = []

    @State private var code = ""
    /// The code has been changed and what is drawn has yet to follow.
    @State private var isCodeAhead = false
    /// The last thing undo would take back is typing, which more typing joins.
    @State private var isTyping = false
    @State private var writing: Task<Void, Never>?
    @FocusState private var isCodeFocused: Bool

    @State private var files: EquationFiles?
    @State private var isDropTargeted = false

    /// Long enough to dot an i or lift for the next term.
    private static let pause: Duration = .milliseconds(900)
    private static let typingPause: Duration = .milliseconds(400)
    private static let canvasSize = CGSize(width: 640, height: 280)

    private var strokes: [SymbolSketchMatcher.Stroke] { drawing.strokes }
    private var original: EquationOriginal? { drawing.original }

    var body: some View {
        VStack(spacing: 12) {
            tools
            canvas
            result
                .frame(maxWidth: .infinity)
                .frame(height: 64)
            codeField
            HStack {
                Text("Read by an on-device model. It can be wrong.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(selection == nil ? "Insert" : "Replace") { insert() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(insertable == nil)
            }
        }
        .frame(width: Self.canvasSize.width)
        .task { await writeSelection() }
        // Restarted by every change, and cancelled while one is being made.
        .task(id: ReadingTrigger(strokes: strokes, isDrawing: isDrawing)) { await read() }
        .task(id: equation?.typst) { await makeFiles() }
        .onChange(of: equation?.typst) { _, typst in
            // Not while typing it, or the space just typed would go.
            if let typst, typst != code.trimmingCharacters(in: .whitespacesAndNewlines) { code = typst }
        }
        .onDisappear {
            writing?.cancel()
            original?.reading.cancel()
        }
    }

    // MARK: Canvas

    private var tools: some View {
        HStack(spacing: 16) {
            Picker("Tool", selection: $tool) {
                Label("Pen", systemImage: "pencil.tip").tag(InkTool.pen)
                Label("Eraser", systemImage: "eraser").tag(InkTool.eraser)
            }
            .pickerStyle(.segmented)
            .labelStyle(.iconOnly)
            .labelsHidden()
            // Only on iOS does it fill the width.
            .frame(width: 120, alignment: .leading)
            Spacer()
            PasteButton(supportedContentTypes: EquationTransfer.padTypes) { paste($0) }
                .help("Paste an equation to edit")
            Button("Undo", systemImage: "arrow.uturn.backward") { undo() }
                #if os(iOS)
                .keyboardShortcut(isCodeFocused ? nil : KeyboardShortcut("z", modifiers: .command))
                #endif
                .disabled(undoStack.isEmpty)
                .help("Undo")
            Button("Redo", systemImage: "arrow.uturn.forward") { redo() }
                #if os(iOS)
                .keyboardShortcut(isCodeFocused ? nil : KeyboardShortcut("z", modifiers: [.command, .shift]))
                #endif
                .disabled(redoStack.isEmpty)
                .help("Redo")
            Button("Clear", systemImage: "trash") { drawn.wrappedValue = [] }
                .disabled(strokes.isEmpty)
                .help("Clear")
        }
        .labelStyle(.iconOnly)
    }

    private var canvas: some View {
        inkCanvas
            .accessibilityLabel("Write an equation")
            .frame(width: Self.canvasSize.width, height: Self.canvasSize.height)
            .background {
                if strokes.isEmpty, !isDrawing, !isWriting {
                    Text("Write or paste an equation")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                }
            }
            .overlay { if isWriting { ProgressView() } }
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
            .clipShape(.rect(cornerRadius: 12))
            .overlay {
                if isDropTargeted { RoundedRectangle(cornerRadius: 12).strokeBorder(.tint, lineWidth: 2) }
            }
            .allowsHitTesting(!isWriting)
            .onDrop(of: EquationTransfer.padTypes, isTargeted: $isDropTargeted) { providers in
                paste(providers)
                return true
            }
    }

    private var inkCanvas: InkCanvas {
        let lineWidth = original?.lineWidth ?? 3
        #if os(macOS)
        return InkCanvas(
            strokes: drawn, isDrawing: $isDrawing, tool: $tool, lineWidth: lineWidth, onUndo: undo, onRedo: redo,
            onCopy: files.map { files in { EquationTransfer.copy(files) } },
            onPaste: { EquationTransfer.code(on: .general, types: EquationTransfer.padTypes).map(paste) }
        )
        #else
        return InkCanvas(strokes: drawn, isDrawing: $isDrawing, tool: $tool, lineWidth: lineWidth)
        #endif
    }

    /// The strokes, with each change kept to be undone.
    private var drawn: Binding<[SymbolSketchMatcher.Stroke]> {
        Binding {
            strokes
        } set: { new in
            guard new != strokes else { return }
            stopTyping()
            remember()
            drawing.strokes = new
            if new.isEmpty {
                drawing.original = nil
                code = ""
            }
        }
    }

    private func remember() {
        undoStack.append(drawing)
        redoStack = []
    }

    private func undo() { step(from: &undoStack, to: &redoStack) }
    private func redo() { step(from: &redoStack, to: &undoStack) }

    private func step(from stack: inout [Drawing], to other: inout [Drawing]) {
        guard !isDrawing, let last = stack.popLast() else { return }
        stopTyping()
        other.append(drawing)
        drawing = last
        // It is read again if it isn't as it was written out.
        phase = .idle
        code = original?.typst ?? ""
    }

    // MARK: Selection

    /// Whether the selected expression is still to appear.
    private var isWriting: Bool { selection != nil && original == nil && !isOutOfReach && undoStack.isEmpty }

    private func writeSelection() async {
        if let selection, original == nil {
            code = selection.source
            do {
                drawing = try await written(selection.source, in: context)
            } catch {
                isOutOfReach = true
            }
        }
        drawForScreenshot()
    }

    private func written(_ typst: String, in context: EquationContext) async throws -> Drawing {
        let original = try await reader.write(typst, in: context, toFit: Self.canvasSize)
        return Drawing(strokes: original.strokes, original: original)
    }

    private func drawForScreenshot() {
        if strokes.isEmpty {
            if let sketch = ScreenshotMode.sketch(centeredIn: Self.canvasSize) { drawing.strokes = sketch }
            return
        }
        for (start, end) in zip(ScreenshotMode.erasure, ScreenshotMode.erasure.dropFirst()) {
            let left = StrokeEraser.erase(strokes, from: start, to: end, radius: Ink.eraserRadius)
            drawn.wrappedValue = left ?? strokes
        }
        drawn.wrappedValue = strokes + (ScreenshotMode.sketch ?? [])
    }

    private var isChanged: Bool { original.map { $0.strokes != strokes } ?? !strokes.isEmpty }

    // MARK: Code

    private var codeField: some View {
        TextField("Typst code", text: Binding { code } set: { changeCode(to: $0) }, axis: .vertical)
            .font(.system(.callout, design: .monospaced))
            .lineLimit(1...4)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(.asciiCapable)
            #endif
            .textFieldStyle(.roundedBorder)
            .focused($isCodeFocused)
            .disabled(isWriting)
            .onSubmit { write(after: .zero) }
    }

    private func changeCode(to new: String) {
        guard new != code else { return }
        code = new
        isCodeAhead = true
        write(after: Self.typingPause)
    }

    /// Writes the code out once no more has been typed for `pause`.
    private func write(after pause: Duration) {
        guard isCodeAhead else { return }
        writing?.cancel()
        writing = Task {
            try? await Task.sleep(for: pause)
            guard !Task.isCancelled else { return }
            let typst = code.trimmingCharacters(in: .whitespacesAndNewlines)
            // What was pasted came with definitions of its own.
            let context = original?.context ?? context
            do {
                let new = typst.isEmpty ? Drawing() : try await written(typst, in: context)
                guard !Task.isCancelled else { return }
                replaceDrawing(with: new, remembering: !isTyping)
                isTyping = true
            } catch {
                guard !Task.isCancelled else { return }
                phase = .invalid(Self.explanation(of: error))
            }
        }
    }

    private func replaceDrawing(with new: Drawing, remembering remembers: Bool) {
        if remembers { remember() }
        original?.reading.cancel()
        drawing = new
        isCodeAhead = false
        phase = .idle
    }

    private func stopTyping() {
        writing?.cancel()
        isCodeAhead = false
        isTyping = false
    }

    /// The first thing Typst found wrong, without where: the line would be
    /// one of a file that nobody has seen.
    private static func explanation(of error: any Error) -> String {
        guard case TypstRenderError.commandFailed(let message) = error, let line = message.split(separator: "\n").first else {
            return String(localized: "This can’t be written out.")
        }
        return String(line.replacing(#/^.*?error: /#, with: ""))
    }

    // MARK: Pasting

    private func paste(_ providers: [NSItemProvider]) {
        Task {
            if let code = await EquationTransfer.code(from: providers, types: EquationTransfer.padTypes) { paste(code) }
        }
    }

    private func paste(_ pasted: EquationCode) {
        // Its own picture, let go of over the canvas.
        guard pasted.typst != equation?.typst else { return }
        stopTyping()
        code = pasted.typst
        isCodeAhead = true
        writing = Task {
            do {
                let new = try await written(pasted)
                guard !Task.isCancelled else { return }
                replaceDrawing(with: new, remembering: true)
            } catch {
                guard !Task.isCancelled else { return }
                phase = .invalid(Self.explanation(of: error))
            }
        }
    }

    /// As it would be in this document if it can be, or else as it was where
    /// it is from.
    private func written(_ pasted: EquationCode) async throws -> Drawing {
        do {
            return try await written(pasted.typst, in: context)
        } catch {
            guard !pasted.preamble.isEmpty else { throw error }
            return try await written(pasted.typst, in: EquationContext(preamble: pasted.preamble))
        }
    }

    // MARK: Result

    private struct ReadingTrigger: Equatable {
        var strokes: [SymbolSketchMatcher.Stroke]
        var isDrawing: Bool
    }

    /// The equation as it stands, once that is known.
    private var equation: ReadEquation? {
        if isCodeAhead { return nil }
        if case .read(let equation) = phase { return equation }
        return isChanged ? nil : original.map { ReadEquation(typst: $0.typst, layout: $0.layout) }
    }

    private var insertable: String? {
        // One that means something only where it is can't be tried out here.
        let typst = equation?.typst ?? (isOutOfReach && isCodeAhead ? code.trimmingCharacters(in: .whitespacesAndNewlines) : "")
        return typst.isEmpty || typst == selection?.source ? nil : typst
    }

    private func insert() {
        guard let insertable else { return }
        onInsert(selection.map { .change($0, to: insertable) } ?? .equation(insertable))
    }

    private func makeFiles() async {
        files = nil
        guard let equation else { return }
        let new = try? await reader.files(equation.typst, in: original?.context ?? context)
        if !Task.isCancelled { files = new }
    }

    @ViewBuilder
    private var result: some View {
        if let equation {
            EquationPicture(layout: equation.layout, files: files)
        } else {
            switch phase {
            case .idle, .read:
                if isOutOfReach, strokes.isEmpty, !isCodeAhead {
                    message("The selection can’t be written out by itself. What you write here takes its place.")
                } else {
                    Color.clear
                }
            case .reading:
                ProgressView()
            case .unreadable:
                message("That couldn’t be read as an equation. Try writing it larger, or with more space between the parts.")
            case .unavailable:
                message("The on-device model isn’t responding. Try again later.")
            case .invalid(let problem):
                Text(verbatim: problem)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private func message(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
    }

    private func read() async {
        // Typing it is another way of saying what it is.
        guard !isCodeAhead else { return }
        // What was read no longer describes what is drawn.
        phase = .idle
        guard !strokes.isEmpty, isChanged, !isDrawing else { return }
        try? await Task.sleep(for: Self.pause)
        guard !Task.isCancelled, !isCodeAhead else { return }
        phase = .reading
        do {
            let equation = try await reader.read(strokes, changing: original, in: context)
            guard !Task.isCancelled, !isCodeAhead else { return }
            phase = .read(equation)
        } catch {
            guard !Task.isCancelled, !isCodeAhead else { return }
            phase = error is EquationReader.Failure || error is TypstRenderError ? .unreadable : .unavailable
        }
    }
}
#endif
