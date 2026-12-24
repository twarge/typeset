// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import SwiftUI
import TypesetCore

/// What was drawn, on its way to the editor.
enum DrawnInsertion {
    case symbol(TypstSymbol)
    /// Math markup, without its dollar signs.
    case equation(String)
    /// The same, to take the place of an expression in the document.
    case change(MathExpression, to: String)
}

/// A sketch of one symbol and the symbols it looks like.
@Observable
final class SymbolSketch {
    var strokes: [SymbolSketchMatcher.Stroke] = [] {
        didSet { match() }
    }
    var isDrawing = false
    /// The shorter side of the canvas.
    var canvasSide: CGFloat = 180
    private(set) var matches: [TypstSymbol] = []
    @ObservationIgnored private var matching: Task<Void, Never>?

    private func match() {
        matching?.cancel()
        guard !strokes.isEmpty else {
            matches = []
            return
        }
        let strokes = strokes, canvasSide = canvasSide
        matching = Task {
            let found = await Self.matches(for: strokes, canvasSide: canvasSide)
            guard !Task.isCancelled else { return }
            matches = found
        }
    }

    /// Off the main actor: the first call reads the symbol list, too.
    @concurrent
    private static func matches(for strokes: [SymbolSketchMatcher.Stroke], canvasSide: CGFloat) async -> [TypstSymbol] {
        SymbolSketchMatcher.bundled?.matches(for: strokes, canvasSide: canvasSide, limit: 24) ?? []
    }
}

/// A symbol as Typst's math font draws it.
struct SymbolGlyph: View {
    var symbol: TypstSymbol
    /// The size of the em, unless the symbol is too large for the frame.
    var size: CGFloat = 22

    var body: some View {
        Canvas { context, frame in
            let box = symbol.outline.boundingBoxOfPath
            guard box.width > 0 || box.height > 0 else { return }
            let scale = min(size, frame.width / max(box.width, 0.01), frame.height / max(box.height, 0.01))
            context.translateBy(x: frame.width / 2, y: frame.height / 2)
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -box.midX, y: -box.midY)
            context.fill(Path(symbol.outline), with: .foreground)
        }
        .accessibilityHidden(true)
    }
}

/// The popover under the Draw Symbol button: somewhere to sketch a symbol, and
/// the names of those it might be. On iPad and Mac it takes whole equations
/// as well, and opens with the selected one written out, to be changed.
struct DrawSymbolView: View {
    /// The expression selected in the editor.
    var selection: MathExpression?
    /// Where an equation will go.
    var context = EquationContext()
    var onInsert: (DrawnInsertion) -> Void

    private enum Mode: String {
        case symbol
        case equation
    }

    @AppStorage("drawSymbol.mode") private var mode = Mode.symbol
    /// With an expression selected it opens on that, whatever was used last.
    @State private var modeForSelection = Mode.equation
    /// Asked once, as the popover opens: it can't change under it.
    @State private var offersEquations = Self.readsEquations

    /// Writing an equation out takes some room, and reading it a model.
    static var readsEquations: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad && EquationReader.isAvailable
        #elseif os(macOS)
        EquationReader.isAvailable
        #else
        false
        #endif
    }

    var body: some View {
        let mode = selection == nil ? $mode : $modeForSelection
        VStack(spacing: 12) {
            if offersEquations {
                Picker("Draw", selection: mode) {
                    Text("Symbol").tag(Mode.symbol)
                    Text("Equation").tag(Mode.equation)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            #if os(iOS) || os(macOS)
            if offersEquations, mode.wrappedValue == .equation {
                EquationSketchView(selection: selection, context: context, onInsert: onInsert)
            } else {
                SymbolSketchView { onInsert(.symbol($0)) }
            }
            #else
            SymbolSketchView { onInsert(.symbol($0)) }
            #endif
        }
        .padding(12)
    }
}

private struct SymbolSketchView: View {
    var onInsert: (TypstSymbol) -> Void

    @State private var sketch = SymbolSketch()

    var body: some View {
        VStack(spacing: 8) {
            SketchPad(strokes: $sketch.strokes, isDrawing: $sketch.isDrawing, prompt: "Draw a symbol")
                .frame(height: 180)
            // Room for the matches before there are any, so that the popover
            // doesn't grow away from the pointer.
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(sketch.matches) { symbol in
                        SymbolRow(symbol: symbol) { onInsert(symbol) }
                            // Return takes the best match.
                            .keyboardShortcut(symbol == sketch.matches.first ? .defaultAction : nil)
                    }
                }
            }
            .frame(height: 6 * SymbolRow.height)
            .overlay {
                if sketch.strokes.isEmpty {
                    Text("Matching symbols and their Typst names appear here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
            }
        }
        .frame(width: 280)
    }
}

private struct SymbolRow: View {
    #if os(macOS)
    static let height: CGFloat = 32
    #else
    static let height: CGFloat = 44
    #endif

    var symbol: TypstSymbol
    var action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                SymbolGlyph(symbol: symbol)
                    .frame(width: 36, height: 26)
                Text(verbatim: symbol.name)
                    .font(.system(.callout, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .frame(height: Self.height)
            .background(.quaternary.opacity(isHovered ? 1 : 0), in: .rect(cornerRadius: 6))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Insert \(symbol.name)")
    }
}
