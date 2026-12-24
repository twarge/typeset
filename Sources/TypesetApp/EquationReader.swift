// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation
import TypesetCore

#if canImport(FoundationModels)
import FoundationModels
#endif

/// A handwritten equation, read.
struct ReadEquation {
    /// Typst's math markup for it, without the dollar signs.
    var typst: String
    /// It typeset.
    var layout: EquationLayout
}

/// Where an equation is set: the document and the file in it, and what comes
/// before the equation there, for the definitions it uses.
struct EquationContext {
    var preamble = ""
    var package: DocumentPackage?
    var path = "main.typ"
}

/// An equation written out by hand, to be changed.
struct EquationOriginal {
    var typst: String
    var context: EquationContext
    var layout: EquationLayout
    /// Placed for the canvas.
    var strokes: [SymbolSketchMatcher.Stroke]
    /// The width of the pen that goes with letters of that size.
    var lineWidth: CGFloat
    /// What the model makes of it as it stands, to compare a change with.
    var reading: Reading

    /// Begun ahead of time, as it takes a moment. It can be called off, and is
    /// then begun again if it turns out to be wanted.
    final class Reading {
        private let read: () async throws -> String
        private var task: Task<String, any Error>?

        init(_ read: @escaping () async throws -> String) { self.read = read }

        @discardableResult
        func begin() -> Task<String, any Error> {
            let task = task ?? Task { try await read() }
            self.task = task
            return task
        }

        func cancel() {
            task?.cancel()
            task = nil
        }
    }
}

/// Reads handwritten equations with the system's on-device language model.
///
/// The model is asked for LaTeX, which it writes well, and
/// `LaTeXMathConverter` turns that into Typst. Whatever comes of it is
/// compiled before it is offered, so a misreading may be the wrong equation
/// but is never one that breaks the document. The drawing stays on the device.
final class EquationReader {
    enum Failure: Error {
        /// The model answered, but not with an equation. Any other error is
        /// the model's own.
        case unreadable
    }

    /// Whether there is a model here that can look at a picture.
    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        let model = SystemLanguageModel.default
        return model.isAvailable && model.capabilities.contains(.vision)
        #else
        return false
        #endif
    }

    private let renderer = TypstRenderer()

    /// Reads what is drawn. If it is a changed `original`, only what changed
    /// in the reading is changed in the source, so that the rest stays as it
    /// was written, whatever the model takes it for.
    func read(
        _ strokes: [SymbolSketchMatcher.Stroke], changing original: EquationOriginal?, in context: EquationContext
    ) async throws -> ReadEquation {
        let typst = try await transcribe(strokes)
        if let original, let before = try? await original.reading.begin().value {
            try Task.checkCancellation()
            let merged = MathSourceMerge.merge(source: original.typst, before: before, after: typst)
            if let equation = try? await typeset(merged, in: original.context) { return equation }
        }
        try Task.checkCancellation()
        return try await typeset(typst, in: original?.context ?? context)
    }

    /// Writes `typst` out by hand, to fit a canvas of `size`. Throws what
    /// Typst has to say if it can't be set by itself.
    func write(_ typst: String, in context: EquationContext, toFit size: CGSize) async throws -> EquationOriginal {
        let emSize: CGFloat = 30
        let layout = try await layout(typst, emSize: emSize, in: context)
        let margin: CGFloat = 24
        let scale = min(1.4, (size.width - 2 * margin) / layout.size.width, (size.height - 2 * margin) / layout.size.height)
        guard scale > 0 else { throw Failure.unreadable }
        let strokes = await Self.strokes(for: layout, emSize: emSize).map { stroke in
            stroke.map {
                CGPoint(
                    x: size.width / 2 + ($0.x - layout.size.width / 2) * scale,
                    y: size.height / 2 + ($0.y - layout.size.height / 2) * scale
                )
            }
        }
        guard !strokes.isEmpty else { throw Failure.unreadable }
        let reading = EquationOriginal.Reading { [self] in try await transcribe(strokes) }
        reading.begin()
        return EquationOriginal(
            typst: typst, context: context, layout: layout, strokes: strokes,
            lineWidth: max(1.5, min(3, 2.4 * scale)), reading: reading
        )
    }

    /// The equation as pictures to take elsewhere.
    func files(_ typst: String, in context: EquationContext) async throws -> EquationFiles {
        do {
            return try await renderer.equationFiles(
                typst, emSize: Self.emSize, preamble: context.preamble, package: context.package, path: context.path
            )
        } catch {
            return try await renderer.equationFiles(typst, emSize: Self.emSize)
        }
    }

    private func layout(_ typst: String, emSize: CGFloat, in context: EquationContext) async throws -> EquationLayout {
        do {
            return try await renderer.equationLayout(
                typst, emSize: emSize, preamble: context.preamble, package: context.package, path: context.path
            )
        } catch {
            // One of the document's definitions may be what is wrong. If not,
            // what is wrong is best said of the equation in its place.
            guard let layout = try? await renderer.equationLayout(typst, emSize: emSize) else { throw error }
            return layout
        }
    }

    /// Off the main actor: thinning symbols takes a moment.
    @concurrent
    private static func strokes(for layout: EquationLayout, emSize: CGFloat) async -> [SymbolSketchMatcher.Stroke] {
        EquationHandwriting.strokes(for: layout, emSize: emSize)
    }

    /// The model's reading of the strokes, as Typst that compiles by itself.
    private func transcribe(_ strokes: [SymbolSketchMatcher.Stroke]) async throws -> String {
        #if canImport(FoundationModels)
        guard let picture = Self.picture(of: strokes) else { throw Failure.unreadable }
        // The first answer is the model's best; if it doesn't hold up, a
        // freer second one sometimes does.
        var modelError: (any Error)?
        for options in [GenerationOptions(samplingMode: .greedy), GenerationOptions(temperature: 0.7)] {
            // These guardrails are the ones for working on what someone wrote
            // themselves. The usual ones refuse some equations.
            let session = LanguageModelSession(
                model: SystemLanguageModel(guardrails: .permissiveContentTransformations),
                instructions: """
                    You transcribe handwritten mathematics into LaTeX. Reply with \
                    the LaTeX of the equation in the picture and nothing else: no \
                    dollar signs, no explanation. Transcribe exactly what is \
                    written. Do not solve, simplify, complete or correct it.
                    """
            )
            do {
                let response = try await session.respond(options: options) {
                    "Transcribe this handwritten equation as LaTeX."
                    Attachment(picture)
                }
                try Task.checkCancellation()
                let typst = try LaTeXMathConverter.typst(fromHandwritten: response.content)
                _ = try await typeset(typst, in: EquationContext())
                return typst
            } catch is LaTeXMathConverter.Failure {
                modelError = nil
            } catch is TypstRenderError {
                modelError = nil
            } catch {
                // The model can fail while it is still being loaded, and
                // answer a moment later.
                modelError = error
                try await Task.sleep(for: .seconds(1))
            }
        }
        if let modelError { throw modelError }
        #endif
        throw Failure.unreadable
    }

    private func typeset(_ typst: String, in context: EquationContext) async throws -> ReadEquation {
        ReadEquation(typst: typst, layout: try await layout(typst, emSize: Self.emSize, in: context))
    }

    /// The size an equation is shown at once read.
    private static let emSize: CGFloat = 18

    /// The strokes in black on white, cropped to them, at a size the model
    /// reads well.
    static func picture(of strokes: [SymbolSketchMatcher.Stroke]) -> CGImage? {
        let points = strokes.joined()
        guard let left = points.map(\.x).min(), let right = points.map(\.x).max(),
              let top = points.map(\.y).min(), let bottom = points.map(\.y).max() else { return nil }
        let margin: CGFloat = 24
        let width = right - left + 2 * margin, height = bottom - top + 2 * margin
        let scale = min(1024 / max(width, height), 3)
        guard let context = CGContext(
            data: nil, width: Int((width * scale).rounded(.up)), height: Int((height * scale).rounded(.up)),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        // The canvas runs down, the context up.
        context.translateBy(x: 0, y: CGFloat(context.height))
        context.scaleBy(x: scale, y: -scale)
        context.translateBy(x: margin - left, y: margin - top)
        context.setStrokeColor(gray: 0, alpha: 1)
        context.setLineWidth(3)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for stroke in strokes {
            guard let first = stroke.first else { continue }
            context.move(to: first)
            for point in stroke.count == 1 ? [first] : Array(stroke.dropFirst()) { context.addLine(to: point) }
            context.strokePath()
        }
        return context.makeImage()
    }
}
