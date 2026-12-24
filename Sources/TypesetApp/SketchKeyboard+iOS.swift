// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

#if os(iOS)
import SwiftUI
import TypesetCore
import UIKit

/// Draw Symbol on iPhone, where a popover would cover the source: a pad that
/// stands in for the keyboard, so the caret and the lines around it stay in
/// view and symbols can be drawn one after another.
struct SketchKeyboard {
    var onInsert: (TypstSymbol) -> Void
    /// Goes back to the ordinary keyboard.
    var onDismiss: () -> Void
}

extension EnvironmentValues {
    /// Set to have the source editor show the sketch pad for its keyboard.
    @Entry var sketchKeyboard: SketchKeyboard? = nil
}

/// Holds the pad where the text view expects a keyboard.
final class SketchKeyboardInputView: UIInputView {
    private static let height: CGFloat = 300
    private let host: UIHostingController<SketchKeyboardView>

    init(keyboard: SketchKeyboard, onDelete: @escaping () -> Void, onSpace: @escaping () -> Void) {
        host = UIHostingController(rootView: SketchKeyboardView(keyboard: keyboard, onDelete: onDelete, onSpace: onSpace))
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: Self.height), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host.view)
        let height = heightAnchor.constraint(equalToConstant: Self.height)
        height.priority = .defaultHigh
        NSLayoutConstraint.activate([
            height,
            host.view.topAnchor.constraint(equalTo: topAnchor),
            host.view.bottomAnchor.constraint(equalTo: bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

struct SketchKeyboardView: View {
    var keyboard: SketchKeyboard
    var onDelete: () -> Void
    var onSpace: () -> Void

    @State private var sketch = SymbolSketch()

    var body: some View {
        VStack(spacing: 8) {
            matches
                .frame(height: 52)
            SketchPad(strokes: $sketch.strokes, isDrawing: $sketch.isDrawing, prompt: "Draw a symbol")
                .onGeometryChange(for: CGFloat.self) { min($0.size.width, $0.size.height) } action: {
                    sketch.canvasSide = $0
                }
            HStack(spacing: 8) {
                key(action: keyboard.onDismiss) {
                    Label("Keyboard", systemImage: "keyboard").labelStyle(.iconOnly)
                }
                .frame(width: 64)
                key(action: onSpace) { Text("space") }
                key(action: onDelete) {
                    Label("Delete", systemImage: "delete.left").labelStyle(.iconOnly)
                }
                .buttonRepeatBehavior(.enabled)
                .frame(width: 64)
            }
            .frame(height: 42)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private var matches: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 8) {
                ForEach(sketch.matches) { symbol in
                    Button {
                        keyboard.onInsert(symbol)
                        // Ready for the next one.
                        sketch.strokes = []
                    } label: {
                        VStack(spacing: 2) {
                            SymbolGlyph(symbol: symbol)
                                .frame(minWidth: 40, maxHeight: .infinity)
                            Text(verbatim: symbol.name)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .background(.background.opacity(0.6), in: .rect(cornerRadius: 8))
                    .accessibilityLabel(Text(verbatim: symbol.name))
                }
            }
        }
        .scrollIndicators(.hidden)
        // New matches start from the best again.
        .id(sketch.matches.first)
    }

    private func key(action: @escaping () -> Void, @ViewBuilder label: () -> some View) -> some View {
        Button(action: action) {
            label()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .background(.background.opacity(0.6), in: .rect(cornerRadius: 8))
    }
}
#endif
