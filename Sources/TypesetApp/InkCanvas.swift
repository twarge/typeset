// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

#if os(iOS) || os(macOS)
import QuartzCore
import TypesetCore

enum InkTool: Hashable {
    case pen
    case eraser

    var other: InkTool { self == .pen ? .eraser : .pen }
}

/// What `InkCanvas` draws with, on either platform: strokes that can be put
/// there, drawn, and rubbed out in part. PencilKit's canvas can do the first
/// two, but its strokes are its own: this one's are points, which is what an
/// eraser has to cut.
final class Ink {
    var strokes: [SymbolSketchMatcher.Stroke] = [] {
        didSet { drawStrokes() }
    }
    var lineWidth: CGFloat = 3 {
        didSet {
            guard lineWidth != oldValue else { return }
            for layer in [strokesLayer, currentLayer] { layer.lineWidth = lineWidth }
        }
    }
    var color = CGColor(gray: 0, alpha: 1) {
        didSet { updateColors() }
    }
    var tool = InkTool.pen
    var onChange: ([SymbolSketchMatcher.Stroke]) -> Void = { _ in }
    var onDrawing: (Bool) -> Void = { _ in }
    private(set) var isDrawing = false

    /// Wide enough to take out a letter in a pass, and small enough to leave
    /// the one next to it.
    static let eraserRadius: CGFloat = 9

    private let strokesLayer = CAShapeLayer()
    private let currentLayer = CAShapeLayer()
    /// Shows how far the eraser reaches while it is down.
    private let eraserLayer = CAShapeLayer()
    /// The tool it was started with, which it keeps.
    private var toolInUse = InkTool.pen
    private var current: SymbolSketchMatcher.Stroke = []

    /// Adds the ink to `layer`, whose y has to run down.
    init(in layer: CALayer) {
        for ink in [strokesLayer, currentLayer] {
            ink.fillColor = nil
            ink.lineCap = .round
            ink.lineJoin = .round
            ink.lineWidth = lineWidth
            layer.addSublayer(ink)
        }
        let radius = Self.eraserRadius
        eraserLayer.path = CGPath(ellipseIn: CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius), transform: nil)
        eraserLayer.lineWidth = 1
        eraserLayer.isHidden = true
        layer.addSublayer(eraserLayer)
        updateColors()
    }

    private func updateColors() {
        withoutAnimation {
            strokesLayer.strokeColor = color
            currentLayer.strokeColor = color
            eraserLayer.strokeColor = color.copy(alpha: 0.5)
            eraserLayer.fillColor = color.copy(alpha: 0.1)
        }
    }

    // MARK: Using a tool

    func begin(at point: CGPoint) {
        isDrawing = true
        toolInUse = tool
        onDrawing(true)
        switch toolInUse {
        case .pen:
            current = [point]
            drawCurrent()
        case .eraser:
            withoutAnimation { eraserLayer.isHidden = false }
            erase(from: point, to: point)
        }
    }

    /// `ahead` is where it is expected next, shown but never kept.
    func move(through points: [CGPoint], ahead: [CGPoint] = []) {
        switch toolInUse {
        case .pen:
            for point in points {
                if let last = current.last, hypot(point.x - last.x, point.y - last.y) < 1 { continue }
                current.append(point)
            }
            drawCurrent(ahead: ahead)
        case .eraser:
            for point in points { erase(from: eraserLayer.position, to: point) }
        }
    }

    func finish(keeping keeps: Bool = true) {
        if toolInUse == .pen, keeps { strokes.append(current) }
        current = []
        drawCurrent()
        withoutAnimation { eraserLayer.isHidden = true }
        isDrawing = false
        onChange(strokes)
        onDrawing(false)
    }

    private func erase(from start: CGPoint, to end: CGPoint) {
        withoutAnimation { eraserLayer.position = end }
        if let left = StrokeEraser.erase(strokes, from: start, to: end, radius: Self.eraserRadius) { strokes = left }
    }

    // MARK: Drawing

    private func drawStrokes() {
        let path = CGMutablePath()
        for stroke in strokes { Self.add(stroke, to: path) }
        withoutAnimation { strokesLayer.path = path }
    }

    private func drawCurrent(ahead: [CGPoint] = []) {
        let path = CGMutablePath()
        Self.add(current + ahead, to: path)
        withoutAnimation { currentLayer.path = path }
    }

    private static func add(_ stroke: SymbolSketchMatcher.Stroke, to path: CGMutablePath) {
        guard let first = stroke.first else { return }
        path.move(to: first)
        // A tap leaves a dot.
        guard stroke.count > 2 else { return path.addLine(to: stroke[stroke.count - 1]) }
        // Through the middles, bending at the points, for a smooth line.
        for (point, next) in zip(stroke.dropFirst(), stroke.dropFirst(2)) {
            path.addQuadCurve(to: CGPoint(x: (point.x + next.x) / 2, y: (point.y + next.y) / 2), control: point)
        }
        path.addLine(to: stroke[stroke.count - 1])
    }

    private func withoutAnimation(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }
}
#endif
