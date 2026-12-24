// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import SwiftUI
import TypesetCore
#if !os(macOS)
import PencilKit
#endif

/// A place to draw with a finger, Apple Pencil or the mouse, which hands back
/// where the strokes went. Setting `strokes` to nothing clears it.
struct SketchCanvas: View {
    @Binding var strokes: [SymbolSketchMatcher.Stroke]
    /// True from touching down until the stroke is in `strokes`.
    @Binding var isDrawing: Bool
    var lineWidth: CGFloat = 5

    var body: some View {
        #if os(macOS)
        DragSketchCanvas(strokes: $strokes, isDrawing: $isDrawing, lineWidth: lineWidth)
        #else
        if ScreenshotMode.sketch != nil {
            // PencilKit doesn't always show ink it was handed, not drawn.
            DragSketchCanvas(strokes: $strokes, isDrawing: $isDrawing, lineWidth: lineWidth)
        } else {
            PencilSketchCanvas(strokes: $strokes, isDrawing: $isDrawing, lineWidth: lineWidth)
        }
        #endif
    }
}

/// The Mac's canvas, which draws the strokes itself.
private struct DragSketchCanvas: View {
    @Binding var strokes: [SymbolSketchMatcher.Stroke]
    @Binding var isDrawing: Bool
    var lineWidth: CGFloat

    @State private var current: SymbolSketchMatcher.Stroke = []

    var body: some View {
        Canvas { context, _ in
            for stroke in strokes + [current] {
                // A click without a drag still leaves a dot.
                var path = Path()
                path.addLines(stroke.count == 1 ? [stroke[0], stroke[0]] : stroke)
                context.stroke(
                    path, with: .foreground,
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
                )
            }
        }
        .contentShape(.rect)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    isDrawing = true
                    current.append(value.location)
                }
                .onEnded { _ in
                    strokes.append(current)
                    current = []
                    isDrawing = false
                }
        )
    }
}

#if !os(macOS)
/// PencilKit's canvas, for its latency and its ink; none of its tools show.
private struct PencilSketchCanvas: UIViewRepresentable {
    @Binding var strokes: [SymbolSketchMatcher.Stroke]
    @Binding var isDrawing: Bool
    var lineWidth: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PKCanvasView {
        let canvas = PKCanvasView()
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        // A finger draws too, whatever the system's Pencil setting.
        canvas.drawingPolicy = .anyInput
        canvas.isScrollEnabled = false
        // PencilKit turns black ink white in the dark by itself.
        canvas.tool = PKInkingTool(.monoline, color: .black, width: lineWidth)
        canvas.delegate = context.coordinator
        canvas.isAccessibilityElement = true
        canvas.accessibilityTraits = .allowsDirectInteraction
        return canvas
    }

    func updateUIView(_ canvas: PKCanvasView, context: Context) {
        context.coordinator.parent = self
        if strokes.isEmpty, !canvas.drawing.strokes.isEmpty, !context.coordinator.isTouching {
            canvas.drawing = PKDrawing()
        }
    }

    final class Coordinator: NSObject, PKCanvasViewDelegate {
        var parent: PencilSketchCanvas
        private(set) var isTouching = false

        init(_ parent: PencilSketchCanvas) { self.parent = parent }

        func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) {
            isTouching = true
            parent.isDrawing = true
        }

        func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
            isTouching = false
            parent.isDrawing = false
        }

        /// Comes after the tool is lifted, once the stroke is in the drawing.
        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            let strokes = canvasView.drawing.strokes.map { stroke in
                stroke.path.interpolatedPoints(by: .distance(3)).map { $0.location.applying(stroke.transform) }
            }
            // Not when it is this view clearing the canvas.
            if strokes.count != parent.strokes.count { parent.strokes = strokes }
        }
    }
}
#endif

/// The canvas with its frame, prompt and Clear button, as every place that
/// takes a sketch shows it.
struct SketchPad: View {
    @Binding var strokes: [SymbolSketchMatcher.Stroke]
    @Binding var isDrawing: Bool
    var prompt: LocalizedStringKey
    var lineWidth: CGFloat = 5

    var body: some View {
        SketchCanvas(strokes: $strokes, isDrawing: $isDrawing, lineWidth: lineWidth)
            .accessibilityLabel(Text(prompt))
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                guard strokes.isEmpty, let sketch = ScreenshotMode.sketch(centeredIn: size) else { return }
                strokes = sketch
            }
            .background {
                if strokes.isEmpty, !isDrawing {
                    Text(prompt)
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                }
            }
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
            .clipShape(.rect(cornerRadius: 12))
            .overlay(alignment: .topTrailing) {
                if !strokes.isEmpty {
                    Button {
                        strokes = []
                    } label: {
                        Label("Clear", systemImage: "xmark.circle.fill")
                            .labelStyle(.iconOnly)
                            .symbolRenderingMode(.hierarchical)
                            .font(.title3)
                            .padding(8)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Clear")
                }
            }
    }
}
