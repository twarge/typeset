// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import Foundation
import TypesetCore
#if os(macOS)
import AppKit
#endif

/// The editor's end of scrolling the code and the preview together.
@MainActor protocol ScrollSyncEditor: AnyObject {
    /// The length of the text, in UTF-16 units.
    var scrollSyncSourceLength: Int { get }
    /// The place in the source at the line the editor is matched by: a
    /// UTF-16 offset, fractional partway down a line of text. Nil while
    /// there is nothing laid out to measure.
    func scrollSyncSourceOffset() -> Double?
    /// Scrolls for `offset` to be at that line.
    func scrollSync(toSourceOffset offset: Double)
}

/// The preview's end.
@MainActor protocol ScrollSyncPreview: AnyObject {
    /// What the document on screen was drawn from.
    var scrollSyncRects: [PreviewSourceRect] { get }
    /// The height of each of its pages, in points.
    var scrollSyncPageHeights: [Double] { get }
    /// The spot on the pages at the line the preview is matched by.
    func scrollSyncSpot() -> PreviewScrollMap.Spot?
    /// Scrolls for `spot` to be at that line.
    func scrollSync(to spot: PreviewScrollMap.Spot)
}

/// What the workspace hands the editor to have it scroll with the preview.
struct EditorScrollSync {
    var link: PreviewScrollSync
    /// The file the editor is showing, as the compiler names it.
    var path: String
    /// Whether that file is the one compiled.
    var spansDocument: Bool
}

/// Scrolls the code and the preview together.
///
/// The two views talk to each other here, directly: a scroll reaches the
/// other pane in the same turn of the run loop, without passing through the
/// workspace view's state. That view is far too large to evaluate once per
/// tick of a trackpad.
///
/// Whichever pane the user is scrolling leads and the other follows. Each
/// view reports only scrolling it can tell the user did; a window being
/// resized, text being laid out or a fresh document being swapped in moves a
/// scroll view too, and none of it should carry the other pane along.
@MainActor final class PreviewScrollSync {
    private enum Side { case editor, preview }

    private weak var editor: (any ScrollSyncEditor)?
    private weak var preview: (any ScrollSyncPreview)?
    private var path = ""
    private var spansDocument = false
    private var map: PreviewScrollMap?
    private var isMapCurrent = false
    /// The pane last scrolled by the user.
    private var leader: Side?
    private var lastPreviewSeek = -TimeInterval.infinity

    /// True while one pane is being scrolled to follow the other. A view
    /// must not report scrolling that happens meanwhile: it is the echo.
    private(set) var isFollowing = false

    // MARK: - The two ends

    func attach(editor: any ScrollSyncEditor, path: String, spansDocument: Bool) {
        if self.editor !== editor || self.path != path || self.spansDocument != spansDocument {
            isMapCurrent = false
            if self.editor !== editor, leader == .editor {
                // Another file, or the same one opened afresh: where it is
                // scrolled to is nothing the user chose just now.
                leader = nil
            }
        }
        self.editor = editor
        self.path = path
        self.spansDocument = spansDocument
    }

    func detach(editor: any ScrollSyncEditor) {
        guard self.editor === editor else { return }
        self.editor = nil
    }

    func attach(preview: any ScrollSyncPreview) {
        guard self.preview !== preview else { return }
        self.preview = preview
        isMapCurrent = false
    }

    func detach(preview: any ScrollSyncPreview) {
        guard self.preview === preview else { return }
        self.preview = nil
        isMapCurrent = false
    }

    // MARK: - Scrolling

    /// The user scrolled the editor, or it went to a place they asked for.
    func editorDidScroll() {
        guard !isFollowing else { return }
        leader = .editor
        followEditor()
    }

    /// The user scrolled the preview.
    func previewDidScroll() {
        guard !isFollowing else { return }
        leader = .preview
        guard let editor, let preview, let map = currentMap(),
              let spot = preview.scrollSyncSpot(), map.covers(spot) else { return }
        isFollowing = true
        defer { isFollowing = false }
        editor.scrollSync(toSourceOffset: map.sourceOffset(for: spot))
    }

    /// The preview is showing a newly compiled document. If it was following
    /// the editor it goes on doing so: the text may sit somewhere else on the
    /// pages now. The editor is never moved for this; it is being typed in.
    func previewDidChange() {
        isMapCurrent = false
        guard leader == .editor, !isFollowing else { return }
        followEditor()
    }

    /// Brings the preview to where the editor is: when syncing is turned on.
    func alignPreviewToEditor() {
        guard !isFollowing else { return }
        leader = .editor
        followEditor()
    }

    private func followEditor() {
        guard let editor, let preview, let map = currentMap(),
              let offset = editor.scrollSyncSourceOffset() else { return }
        isFollowing = true
        defer { isFollowing = false }
        preview.scrollSync(to: map.spot(forSourceOffset: offset))
    }

    // MARK: - Clicks in the preview

    /// The user clicked the preview to go to the source. The editor is about
    /// to jump there, and the preview must stay under the pointer rather
    /// than follow it.
    func previewDidSeek() {
        lastPreviewSeek = ProcessInfo.processInfo.systemUptime
        leader = .preview
    }

    /// Whether the editor going somewhere of its own accord (the outline, a
    /// search result, a definition) takes the preview with it: yes, unless
    /// it is going where a click in the preview just sent it.
    var editorNavigationLeads: Bool {
        ProcessInfo.processInfo.systemUptime - lastPreviewSeek > 1
    }

    // MARK: - The map

    /// Built when first needed after a compile, not on every one: most
    /// compiles come from typing, with nothing being scrolled.
    private func currentMap() -> PreviewScrollMap? {
        if !isMapCurrent {
            isMapCurrent = true
            map = preview.flatMap { preview in
                PreviewScrollMap(
                    rects: preview.scrollSyncRects,
                    path: path,
                    pageHeights: preview.scrollSyncPageHeights,
                    sourceLength: editor?.scrollSyncSourceLength,
                    spansDocument: spansDocument
                )
            }
        }
        return map
    }
}

#if os(macOS)
/// Tells scrolling the user is doing from scrolling that happens to a view.
@MainActor enum ScrollSyncInput {
    /// Events older than this are not what is moving anything now.
    /// `NSApp.currentEvent` is only the last event handled, however long ago.
    private static let freshness: TimeInterval = 0.5

    /// Whether the scrolling `view` is seeing right now is the user's: a
    /// wheel or trackpad over it, or a key pressed with the keyboard in it
    /// (typing past the last line, Page Down), or the rest of a scroll the
    /// user began (`isLiveScrolling`: the scroller being dragged, a flick
    /// still coasting).
    ///
    /// A key let go counts like one pressed: Page Down scrolls a text view
    /// over a quarter of a second, most of it after the key is up again, and
    /// AppKit announces nothing about that animation.
    static func isUserScroll(in view: NSView, isLiveScrolling: Bool) -> Bool {
        if isLiveScrolling { return true }
        guard let event = freshEvent(in: view) else { return false }
        switch event.type {
        case .scrollWheel:
            return isPointer(of: event, over: view)
        case .keyDown, .keyUp:
            guard let responder = view.window?.firstResponder as? NSView else { return false }
            return responder === view || responder.isDescendant(of: view)
        default:
            return false
        }
    }

    /// Whether a live scroll now starting in `view` is the user's. AppKit
    /// announces its own animated scrolls the same way.
    static func beginsUserScroll(in view: NSView) -> Bool {
        guard let event = freshEvent(in: view) else { return false }
        switch event.type {
        case .scrollWheel, .beginGesture, .leftMouseDown, .leftMouseDragged:
            return isPointer(of: event, over: view)
        default:
            return false
        }
    }

    private static func freshEvent(in view: NSView) -> NSEvent? {
        guard let event = NSApp.currentEvent, let window = view.window, event.window === window,
              ProcessInfo.processInfo.systemUptime - event.timestamp < freshness else { return nil }
        return event
    }

    private static func isPointer(of event: NSEvent, over view: NSView) -> Bool {
        view.bounds.contains(view.convert(event.locationInWindow, from: nil))
    }
}
#endif
