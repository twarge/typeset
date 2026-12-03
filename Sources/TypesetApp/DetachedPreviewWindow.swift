// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
import AppKit
import SwiftUI

/// The window a document's preview moves to while View > Preview in Separate
/// Window is on.
///
/// It takes the keyboard like any other window but never becomes the main
/// one. The document window stays main underneath it, which is what keeps
/// Save, Rename, Revert and the rest of the File menu reaching the document
/// while the preview has the keyboard.
final class DetachedPreviewWindow: NSWindow {
    override var canBecomeMain: Bool { false }
}

/// Shows `content` in a window of its own for as long as there is content to
/// show, and takes the window down when there is none.
///
/// The window belongs to the document window this view sits in: it is named
/// after it, comes forward with it, and closes with it. Everything on screen
/// still lives in the workspace view, which hands over fresh content on each
/// of its updates, exactly as it would to a pane of its own window.
struct DetachedPreviewPresenter: NSViewRepresentable {
    /// What the window shows; nil while there is no window.
    var content: AnyView?
    /// Bumped to bring the preview window forward and hand it the keyboard.
    var previewFocusRequest: Int
    /// Bumped to bring the preview window into view without taking the
    /// keyboard from the editor.
    var previewRaiseRequest: Int
    /// Bumped to hand the keyboard back to the document window.
    var documentFocusRequest: Int
    /// The user closed the window, as opposed to it being taken down.
    var onClose: () -> Void

    func makeNSView(context: Context) -> AnchorView {
        AnchorView()
    }

    func updateNSView(_ anchor: AnchorView, context: Context) {
        anchor.update(with: self)
    }

    static func dismantleNSView(_ anchor: AnchorView, coordinator: ()) {
        anchor.dismissPreviewWindow()
    }

    /// Sits invisibly in the document window, which is how the preview
    /// window finds the window it belongs to.
    final class AnchorView: NSView, NSWindowDelegate {
        private static let frameAutosaveName = "Typeset.PreviewWindow"

        private var presenter: DetachedPreviewPresenter?
        private var previewWindow: DetachedPreviewWindow?
        private var hostingView: NSHostingView<AnyView>?
        private var handledPreviewFocusRequest = 0
        private var handledPreviewRaiseRequest = 0
        private var handledDocumentFocusRequest = 0
        private var isSyncScheduled = false
        private weak var observedDocumentWindow: NSWindow?
        private var titleObservation: NSKeyValueObservation?

        isolated deinit {
            dismissPreviewWindow()
        }

        func update(with presenter: DetachedPreviewPresenter) {
            if self.presenter == nil {
                // Whatever the requests counted up to before this view
                // existed was never addressed to it.
                handledPreviewFocusRequest = presenter.previewFocusRequest
                handledPreviewRaiseRequest = presenter.previewRaiseRequest
                handledDocumentFocusRequest = presenter.documentFocusRequest
            }
            self.presenter = presenter
            if let content = presenter.content {
                hostingView?.rootView = content
            }
            let isUp = previewWindow != nil
            let shouldBeUp = presenter.content != nil && window != nil
            if isUp != shouldBeUp
                || presenter.previewFocusRequest != handledPreviewFocusRequest
                || presenter.previewRaiseRequest != handledPreviewRaiseRequest
                || presenter.documentFocusRequest != handledDocumentFocusRequest {
                scheduleSync()
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observeDocumentWindow()
            scheduleSync()
        }

        /// Windows are ordered and made key on a run-loop turn of their own,
        /// never from inside the SwiftUI update that asked for it.
        private func scheduleSync() {
            guard !isSyncScheduled else { return }
            isSyncScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isSyncScheduled = false
                self.sync()
            }
        }

        private func sync() {
            guard let presenter else { return }
            if let content = presenter.content, let documentWindow = window {
                // Not before the document window is on screen. Until then it
                // is still being put where it belongs (its restored frame,
                // the cascade from the last document), and the preview is
                // placed beside it; `documentWindowDidChangeOcclusionState`
                // comes back for it.
                if previewWindow == nil, documentWindow.isVisible {
                    presentPreviewWindow(content: content, beside: documentWindow)
                }
            } else {
                dismissPreviewWindow()
            }

            if presenter.previewFocusRequest != handledPreviewFocusRequest {
                handledPreviewFocusRequest = presenter.previewFocusRequest
                handledPreviewRaiseRequest = presenter.previewRaiseRequest
                previewWindow?.makeKeyAndOrderFront(nil)
            } else if presenter.previewRaiseRequest != handledPreviewRaiseRequest {
                handledPreviewRaiseRequest = presenter.previewRaiseRequest
                if let previewWindow {
                    if previewWindow.isMiniaturized {
                        previewWindow.deminiaturize(nil)
                    } else {
                        previewWindow.orderFront(nil)
                    }
                }
            }
            if presenter.documentFocusRequest != handledDocumentFocusRequest {
                handledDocumentFocusRequest = presenter.documentFocusRequest
                window?.makeKeyAndOrderFront(nil)
            }
        }

        // MARK: - The preview window

        private func presentPreviewWindow(content: AnyView, beside documentWindow: NSWindow) {
            let hostingView = NSHostingView(rootView: content)
            // The window is the user's to size; the content fills whatever
            // it is given.
            hostingView.sizingOptions = []

            let previewWindow = DetachedPreviewWindow(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 800),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: true
            )
            previewWindow.isReleasedWhenClosed = false
            // Reopening the document brings the preview back; it has nothing
            // to restore by itself.
            previewWindow.isRestorable = false
            previewWindow.tabbingMode = .disallowed
            previewWindow.contentMinSize = NSSize(width: 320, height: 240)
            previewWindow.contentView = hostingView
            previewWindow.delegate = self

            if !previewWindow.setFrameUsingName(Self.frameAutosaveName) {
                previewWindow.setFrame(Self.initialFrame(beside: documentWindow), display: false)
            }
            // Only one window at a time can keep its frame under a name, so
            // the first preview up is the one remembered. Another document's
            // starts from the same spot, stepped aside to leave both title
            // bars in reach.
            if !previewWindow.setFrameAutosaveName(Self.frameAutosaveName) {
                let others = NSApp.windows.filter { $0 is DetachedPreviewWindow && $0.isVisible }.count
                let step = CGFloat(max(1, others)) * 26
                previewWindow.setFrameOrigin(NSPoint(
                    x: previewWindow.frame.minX + step,
                    y: previewWindow.frame.minY - step
                ))
            }

            self.previewWindow = previewWindow
            self.hostingView = hostingView
            updateTitle()
            // In front, but the keyboard stays where it is: opening a
            // document or switching the mode on is not a reason to take the
            // caret out of the editor.
            previewWindow.orderFront(nil)
        }

        /// Takes the window down without it counting as the user closing it.
        func dismissPreviewWindow() {
            guard let previewWindow else { return }
            self.previewWindow = nil
            hostingView = nil
            previewWindow.delegate = nil
            // Frees the name for the next preview window; the frame saved
            // under it stays.
            previewWindow.setFrameAutosaveName("")
            previewWindow.close()
        }

        /// Beside the document window where the screen has room, at the
        /// document window's height.
        private static func initialFrame(beside documentWindow: NSWindow) -> NSRect {
            let visible = (documentWindow.screen ?? NSScreen.main)?.visibleFrame
                ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let documentFrame = documentWindow.frame
            let gap: CGFloat = 12
            let size = NSSize(
                width: min(680, visible.width),
                height: min(max(documentFrame.height, 480), visible.height)
            )
            var origin = NSPoint(x: documentFrame.maxX + gap, y: documentFrame.maxY - size.height)
            if origin.x + size.width > visible.maxX {
                let left = documentFrame.minX - gap - size.width
                origin.x = left >= visible.minX ? left : visible.maxX - size.width
            }
            origin.y = min(max(origin.y, visible.minY), visible.maxY - size.height)
            return NSRect(origin: origin, size: size)
        }

        private func updateTitle() {
            guard let previewWindow else { return }
            let documentTitle = window?.title ?? ""
            previewWindow.title = documentTitle.isEmpty
                ? String(localized: "Preview")
                : String(localized: "\(documentTitle) — Preview")
        }

        // MARK: - The document window

        private func observeDocumentWindow() {
            guard observedDocumentWindow !== window else { return }
            let center = NotificationCenter.default
            if let observedDocumentWindow {
                center.removeObserver(self, name: NSWindow.willCloseNotification, object: observedDocumentWindow)
                center.removeObserver(self, name: NSWindow.didBecomeMainNotification, object: observedDocumentWindow)
                center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: observedDocumentWindow)
            }
            titleObservation = nil
            observedDocumentWindow = window
            guard let window else { return }
            center.addObserver(
                self,
                selector: #selector(documentWindowWillClose(_:)),
                name: NSWindow.willCloseNotification,
                object: window
            )
            center.addObserver(
                self,
                selector: #selector(documentWindowDidBecomeMain(_:)),
                name: NSWindow.didBecomeMainNotification,
                object: window
            )
            center.addObserver(
                self,
                selector: #selector(documentWindowDidChangeOcclusionState(_:)),
                name: NSWindow.didChangeOcclusionStateNotification,
                object: window
            )
            titleObservation = window.observe(\.title) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.updateTitle()
                }
            }
        }

        @objc private func documentWindowWillClose(_ notification: Notification) {
            dismissPreviewWindow()
        }

        /// The document window has come on screen (opened, unhidden, out of
        /// the Dock): a preview that was waiting for it can go up.
        @objc private func documentWindowDidChangeOcclusionState(_ notification: Notification) {
            guard previewWindow == nil, presenter?.content != nil else { return }
            scheduleSync()
        }

        /// Switching to a document brings its preview up with it, to just
        /// beneath the document window: several documents' previews tend to
        /// share one spot (a second display), and the one on top should be
        /// the one being written.
        @objc private func documentWindowDidBecomeMain(_ notification: Notification) {
            guard let previewWindow, let documentWindow = window,
                  previewWindow.isVisible, !previewWindow.isKeyWindow,
                  previewWindow.isOnActiveSpace, documentWindow.isOnActiveSpace
            else { return }
            previewWindow.order(.below, relativeTo: documentWindow.windowNumber)
        }

        // MARK: - NSWindowDelegate

        /// The preview can't be main, so taking the keyboard would leave
        /// whichever document was main before in charge of the File menu.
        /// Its own document takes over instead, and comes up beneath it.
        func windowDidBecomeKey(_ notification: Notification) {
            guard let previewWindow, let documentWindow = window, !documentWindow.isMainWindow else { return }
            documentWindow.makeMain()
            if documentWindow.isVisible, !documentWindow.isMiniaturized,
               documentWindow.isOnActiveSpace, previewWindow.isOnActiveSpace {
                documentWindow.order(.below, relativeTo: previewWindow.windowNumber)
            }
        }

        func windowWillClose(_ notification: Notification) {
            guard let closing = notification.object as? NSWindow, closing === previewWindow else { return }
            previewWindow = nil
            hostingView = nil
            closing.delegate = nil
            closing.setFrameAutosaveName("")
            presenter?.onClose()
        }
    }
}
#endif
