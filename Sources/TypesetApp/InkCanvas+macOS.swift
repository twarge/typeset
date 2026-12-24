// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
import AppKit
import SwiftUI
import TypesetCore

/// A canvas to draw on with the mouse, the trackpad or a tablet, and to erase
/// from.
struct InkCanvas: NSViewRepresentable {
    @Binding var strokes: [SymbolSketchMatcher.Stroke]
    /// True from pressing the button until letting go, with either tool.
    @Binding var isDrawing: Bool
    @Binding var tool: InkTool
    var lineWidth: CGFloat
    var onUndo: () -> Void
    var onRedo: () -> Void
    /// Nil while there is nothing to copy.
    var onCopy: (() -> Void)?
    var onPaste: () -> Void

    func makeNSView(context: Context) -> InkCanvasView {
        let view = InkCanvasView()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.image)
        return view
    }

    func updateNSView(_ view: InkCanvasView, context: Context) {
        let ink = view.ink
        ink.lineWidth = lineWidth
        if ink.tool != tool {
            ink.tool = tool
            view.window?.invalidateCursorRects(for: view)
        }
        ink.onChange = { strokes = $0 }
        ink.onDrawing = { isDrawing = $0 }
        view.onSwitchTool = { tool = tool.other }
        view.onUndo = onUndo
        view.onRedo = onRedo
        view.onCopy = onCopy
        view.onPaste = onPaste
        // Not during a drag: the ink is ahead of SwiftUI there.
        if !ink.isDrawing, ink.strokes != strokes { ink.strokes = strokes }
    }
}

final class InkCanvasView: NSView, NSUserInterfaceValidations {
    private(set) var ink: Ink
    var onSwitchTool: () -> Void = {}
    var onUndo: () -> Void = {}
    var onRedo: () -> Void = {}
    var onCopy: (() -> Void)?
    var onPaste: () -> Void = {}

    override init(frame: CGRect) {
        let layer = CALayer()
        ink = Ink(in: layer)
        super.init(frame: frame)
        self.layer = layer
        wantsLayer = true
        updateColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColor()
    }

    private func updateColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance { ink.color = NSColor.labelColor.cgColor }
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        // Every place the mouse passes, not one for each frame.
        NSEvent.isMouseCoalescingEnabled = false
        ink.begin(at: place(of: event))
    }

    override func mouseDragged(with event: NSEvent) {
        guard ink.isDrawing else { return }
        ink.move(through: [place(of: event)])
    }

    override func mouseUp(with event: NSEvent) {
        guard ink.isDrawing else { return }
        NSEvent.isMouseCoalescingEnabled = true
        ink.move(through: [place(of: event)])
        ink.finish()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Or the field for the code would have the keyboard to begin with.
        guard let window else { return }
        window.initialFirstResponder = self
        window.makeFirstResponder(self)
    }

    override func viewWillMove(toWindow window: NSWindow?) {
        super.viewWillMove(toWindow: window)
        if window == nil, ink.isDrawing { NSEvent.isMouseCoalescingEnabled = true }
    }

    private func place(of event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: ink.tool == .pen ? .crosshair : Self.eraserCursor)
    }

    /// A ring as wide as what it rubs out, light in dark so that it shows on
    /// either.
    private static let eraserCursor: NSCursor = {
        let radius = Ink.eraserRadius, side = 2 * radius + 4
        let image = NSImage(size: CGSize(width: side, height: side), flipped: false) { rect in
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 2, dy: 2))
            ring.lineWidth = 3
            NSColor.white.withAlphaComponent(0.8).setStroke()
            ring.stroke()
            ring.lineWidth = 1
            NSColor.black.setStroke()
            ring.stroke()
            return true
        }
        return NSCursor(image: image, hotSpot: CGPoint(x: side / 2, y: side / 2))
    }()

    // MARK: Keys

    override var acceptsFirstResponder: Bool { true }

    @objc func copy(_ sender: Any?) { onCopy?() }
    @objc func paste(_ sender: Any?) { onPaste() }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(copy(_:)) ? onCopy != nil : true
    }

    /// ⌘Z and ⇧⌘Z, taken here and not by the buttons: SwiftUI gives ⌘Z to
    /// Redo's ⇧⌘Z while Undo is disabled. They are taken with nothing left to
    /// undo, too, or they would go on to the document behind.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        // Text has undo of its own.
        guard event.charactersIgnoringModifiers?.lowercased() == "z", !(window?.firstResponder is NSText) else {
            return super.performKeyEquivalent(with: event)
        }
        switch modifiers {
        case .command: onUndo()
        case [.command, .shift]: onRedo()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    // MARK: Apple Pencil

    /// A double tap on the Pencil, with an iPad as the Mac's display.
    override func changeMode(with event: NSEvent) { onSwitchTool() }
}
#endif
