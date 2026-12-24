// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

#if os(iOS)
import SwiftUI
import TypesetCore
import UIKit

/// A canvas to draw on with a finger or Apple Pencil, and to erase from.
struct InkCanvas: UIViewRepresentable {
    @Binding var strokes: [SymbolSketchMatcher.Stroke]
    /// True from touching down until lifting off, with either tool.
    @Binding var isDrawing: Bool
    @Binding var tool: InkTool
    var lineWidth: CGFloat

    func makeUIView(context: Context) -> InkCanvasView {
        let view = InkCanvasView()
        view.isAccessibilityElement = true
        view.accessibilityTraits = .allowsDirectInteraction
        return view
    }

    func updateUIView(_ view: InkCanvasView, context: Context) {
        let ink = view.ink
        ink.lineWidth = lineWidth
        ink.tool = tool
        ink.onChange = { strokes = $0 }
        ink.onDrawing = { isDrawing = $0 }
        view.onSwitchTool = { tool = tool.other }
        // Not under a touch: the ink is ahead of SwiftUI there.
        if !ink.isDrawing, ink.strokes != strokes { ink.strokes = strokes }
    }
}

/// Recognizes any touch as it lands, so that no gesture around the canvas can
/// take it: a popover closes with a swipe that starts anywhere in it. The view
/// gets the touches as usual.
private final class TouchClaim: UIGestureRecognizer {
    private var claimed: Set<UITouch> = []

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        claimed.formUnion(touches)
        state = state == .possible ? .began : .changed
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { state = .changed }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { release(touches, as: .ended) }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { release(touches, as: .cancelled) }

    override func reset() { claimed = [] }

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    private func release(_ touches: Set<UITouch>, as end: State) {
        claimed.subtract(touches)
        state = claimed.isEmpty ? end : .changed
    }
}

final class InkCanvasView: UIView, UIPencilInteractionDelegate {
    private(set) lazy var ink = Ink(in: layer)
    var onSwitchTool: () -> Void = {}

    private var touch: UITouch?
    /// Once a Pencil has been used here, a finger is a resting hand.
    private var usesPencil = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        addGestureRecognizer(TouchClaim())
        addInteraction(UIPencilInteraction(delegate: self))
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: Self, _) in view.updateColor() }
        updateColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func updateColor() { ink.color = UIColor.label.resolvedColor(with: traitCollection).cgColor }

    // MARK: Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let pencil = touches.first { $0.type == .pencil }
        if pencil != nil, !usesPencil {
            usesPencil = true
            // What the hand has drawn, coming down first, is not a stroke.
            if touch != nil { finish(keeping: false) }
        }
        guard touch == nil, let new = pencil ?? (usesPencil ? nil : touches.first) else { return }
        touch = new
        ink.begin(at: new.preciseLocation(in: self))
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch, touches.contains(touch) else { return }
        follow(touch, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch, touches.contains(touch) else { return }
        follow(touch, with: event)
        finish(keeping: true)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch, touches.contains(touch) else { return }
        finish(keeping: false)
    }

    private func follow(_ touch: UITouch, with event: UIEvent?) {
        func places(_ touches: [UITouch]) -> [CGPoint] { touches.map { $0.preciseLocation(in: self) } }
        ink.move(
            through: places(event?.coalescedTouches(for: touch) ?? [touch]),
            ahead: places(event?.predictedTouches(for: touch) ?? [])
        )
    }

    private func finish(keeping keeps: Bool) {
        touch = nil
        ink.finish(keeping: keeps)
    }

    // MARK: Apple Pencil

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        // Any other choice in Settings is for a tool this canvas doesn't have,
        // where changing to the eraser is still what a double tap is for.
        switch UIPencilInteraction.preferredTapAction {
        case .ignore, .runSystemShortcut: break
        default: onSwitchTool()
        }
    }

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        // A squeeze is for a palette unless it was set to change tools.
        guard squeeze.phase == .ended,
              [.switchEraser, .switchPrevious].contains(UIPencilInteraction.preferredSqueezeAction) else { return }
        onSwitchTool()
    }
}
#endif
