// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import SwiftUI
import TipKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Launch arguments that put Typeset in a known state for screenshots, as
/// `Scripts/screenshots.sh` takes them. Without `-ScreenshotMode YES` none
/// of them does anything.
///
///     -ScreenshotMode YES          no tips and no settings sync; the document
///                                  is left as it was opened (no view state
///                                  saved into it), and on iOS the editor is
///                                  not focused, so no caret blinks and no
///                                  keyboard comes up
///     -ScreenshotDocument Typeset  (iOS) opens tmp/Screenshots/Typeset.typeset
///                                  in the app's container as the document
///                                  browser comes up
///     -ScreenshotSidebar outline   the sidebar open on that tab: files,
///                                  outline, figures, references or search;
///                                  on the Mac at its ideal width, not one
///                                  an earlier run saved
///     -ScreenshotPanes source      the panes that show: source, both or preview
///     -ScreenshotLog YES           the compile log open
///     -ScreenshotCaret "#figure("  the caret just after the first "#figure("
///                                  in the open file, with the help the
///                                  language server offers there
///     -ScreenshotComplete YES      with -ScreenshotCaret: its completions
///                                  instead, as Complete (⌘Space) asks
///     -ScreenshotSketch 9,4,7,8/…  Draw Symbol open with this drawn on it, in
///                                  the middle of the pad: each stroke's
///                                  points as x,y,x,y in points, a slash
///                                  between strokes. With -ScreenshotCaret
///                                  the caret goes there without the help
///     -ScreenshotSelect f%20=%200  (iPad, macOS) the first match of this
///                                  text, percent-encoded, selected, and
///                                  Draw Symbol open with it written out;
///                                  -ScreenshotSketch then adds to it, its
///                                  points where they are on the pad
///     -ScreenshotErase 9,4,7,8     with -ScreenshotSelect: the way an eraser
///                                  has gone over it first
///     -ScreenshotWindow 1020x708   (macOS) the window's size, in points, with
///                                  the app brought to the front
///
/// On the Mac the script hands the app the document itself, as Finder would.
/// The app's own settings are launch arguments too: `-appearance.theme dark`
/// and `-workspace.splitBehavior automatic`, or `-drawSymbol.mode equation`.
///
/// Each is a launch argument, so it lasts for that run only and is never
/// saved: the argument domain sits above the app's own settings.
enum ScreenshotMode {
    private static var defaults: UserDefaults { .standard }

    static var isOn: Bool { defaults.bool(forKey: "ScreenshotMode") }

    /// The sidebar tab to open on, by its raw value; nil leaves the sidebar
    /// as the document saved it.
    static var sidebarTab: String? { isOn ? defaults.string(forKey: "ScreenshotSidebar") : nil }

    /// The panes to show; nil leaves them as the document saved them.
    static var panes: WorkspaceViewMode? {
        guard isOn, let raw = defaults.string(forKey: "ScreenshotPanes") else { return nil }
        return WorkspaceViewMode(rawValue: raw)
    }

    static var showsLog: Bool { isOn && defaults.bool(forKey: "ScreenshotLog") }

    /// Where the caret goes: just after the first match of this text.
    static var caretMarker: String? { isOn ? defaults.string(forKey: "ScreenshotCaret") : nil }

    static var requestsCompletion: Bool { isOn && defaults.bool(forKey: "ScreenshotComplete") }

    /// The expression to select and open Draw Symbol with.
    static var selection: String? {
        isOn ? defaults.string(forKey: "ScreenshotSelect")?.removingPercentEncoding : nil
    }

    /// The strokes to show in Draw Symbol.
    static let sketch = strokes(for: "ScreenshotSketch")

    /// Where an eraser has gone over the selected expression.
    static let erasure = strokes(for: "ScreenshotErase")?.first ?? []

    private static func strokes(for key: String) -> [[CGPoint]]? {
        guard isOn, let text = defaults.string(forKey: key) else { return nil }
        return text.split(separator: "/").map { stroke in
            let numbers = stroke.split(separator: ",").compactMap { Double($0) }
            return stride(from: 0, to: numbers.count - 1, by: 2).map { CGPoint(x: numbers[$0], y: numbers[$0 + 1]) }
        }
    }

    /// `sketch`, moved to the middle of a pad this size.
    static func sketch(centeredIn size: CGSize) -> [[CGPoint]]? {
        guard let sketch, size.width > 0, size.height > 0 else { return nil }
        let xs = sketch.joined().map(\.x), ys = sketch.joined().map(\.y)
        guard let left = xs.min(), let right = xs.max(), let top = ys.min(), let bottom = ys.max() else { return nil }
        let dx = (size.width - left - right) / 2, dy = (size.height - top - bottom) / 2
        return sketch.map { $0.map { CGPoint(x: $0.x + dx, y: $0.y + dy) } }
    }

    /// Called once, as the app starts, before TipKit is configured.
    @MainActor
    static func start() {
        guard isOn else { return }
        Tips.hideAllTipsForTesting()
        #if os(iOS) || os(visionOS)
        startOpeningDocument()
        #endif
    }

    /// Notes, for the script, that the document has been compiled: it waits
    /// for `tmp/ScreenshotReady` in the app's container before it looks for
    /// a still screen. Until then the document browser, a blank launch
    /// window or an empty preview can stand still long enough to be taken
    /// for the finished screen. Nothing on the Mac, where the script waits
    /// for the window instead.
    static func noteCompiled() {
        #if os(iOS) || os(visionOS)
        guard isOn else { return }
        let marker = FileManager.default.temporaryDirectory.appending(path: "ScreenshotReady")
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        try? Data().write(to: marker)
        #endif
    }

    /// Takes the marker away when the document's window closes. iOS can tear
    /// a scene down and open the document again in the same process, and the
    /// script then knows to capture again.
    static func noteClosed() {
        #if os(iOS) || os(visionOS)
        guard isOn else { return }
        try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appending(path: "ScreenshotReady"))
        #endif
    }

    #if os(macOS)
    /// The window size the screenshot wants, from `-ScreenshotWindow WxH`.
    static var windowSize: CGSize? {
        guard isOn, let text = defaults.string(forKey: "ScreenshotWindow") else { return nil }
        let parts = text.lowercased().split(separator: "x").compactMap { Double($0) }
        guard parts.count == 2 else { return nil }
        return CGSize(width: parts[0], height: parts[1])
    }
    #endif

    #if os(iOS) || os(visionOS)
    /// The document to open, from `-ScreenshotDocument <name>`: a package the
    /// script put in the app's temporary folder. Not in Documents: the Files
    /// service notices a new file there a while after it is written, and a
    /// document opened from it before then is closed again when it does.
    private static var documentURL: URL? {
        guard isOn, let name = defaults.string(forKey: "ScreenshotDocument") else { return nil }
        return FileManager.default.temporaryDirectory
            .appending(path: "Screenshots", directoryHint: .isDirectory)
            .appending(path: "\(name).typeset", directoryHint: .isDirectory)
    }

    @MainActor private static var hasOpenedDocument = false

    /// Opens the document in the first window, the document browser's, as a
    /// tap on it would.
    @MainActor
    private static func startOpeningDocument() {
        guard documentURL != nil else { return }
        NotificationCenter.default.addObserver(
            forName: UIWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { notification in
            let window = notification.object as? UIWindow
            MainActor.assumeIsolated {
                guard !hasOpenedDocument, let window else { return }
                hasOpenedDocument = true
                openDocument(in: window, attempts: 240)
            }
        }
    }

    /// The browser comes a moment after the window: it is looked for every
    /// quarter of a second, `attempts` times in all, and given a second to
    /// settle once it is there. iOS has no call that opens a document in a
    /// `DocumentGroup`, so the browser's delegate is told the document was
    /// picked.
    @MainActor
    private static func openDocument(in window: UIWindow, attempts: Int) {
        guard let browser = window.rootViewController?.documentBrowser else {
            if attempts > 1 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    openDocument(in: window, attempts: attempts - 1)
                }
            } else {
                NSLog("Typeset: no document browser to open the screenshot document in")
            }
            return
        }
        guard let url = documentURL, FileManager.default.fileExists(atPath: url.path) else {
            NSLog("Typeset: no screenshot document at %@", documentURL?.path ?? "(none)")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            guard let pick = browser.delegate?.documentBrowser(_:didPickDocumentsAt:) else {
                NSLog("Typeset: the document browser cannot be asked to open the screenshot document")
                return
            }
            pick(browser, [url])
        }
    }
    #endif
}

#if os(iOS) || os(visionOS)
private extension UIViewController {
    /// The document browser in this controller's hierarchy, presented
    /// controllers included.
    var documentBrowser: UIDocumentBrowserViewController? {
        if let browser = self as? UIDocumentBrowserViewController {
            return browser
        }
        for child in children {
            if let browser = child.documentBrowser {
                return browser
            }
        }
        return presentedViewController?.documentBrowser
    }
}
#endif

extension View {
    /// Sizes and places a document window for a screenshot, and brings the
    /// app to the front so the window draws as the active one. Nothing
    /// otherwise, and nothing on iOS.
    @ViewBuilder
    func screenshotWindow() -> some View {
        #if os(macOS)
        if let size = ScreenshotMode.windowSize {
            background(ScreenshotWindowSizer(size: size))
        } else {
            self
        }
        #else
        self
        #endif
    }
}

#if os(macOS)
private struct ScreenshotWindowSizer: NSViewRepresentable {
    let size: CGSize

    func makeNSView(context: Context) -> NSView { SizingView(size: size) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class SizingView: NSView {
        let size: CGSize

        init(size: CGSize) {
            self.size = size
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            // After SwiftUI has given the window its own size.
            DispatchQueue.main.async { [size] in
                let visible = window.screen?.visibleFrame ?? .zero
                window.isRestorable = false
                // Against the right edge of the screen, which keeps the wide
                // popover of a button near the window's edge inside it.
                window.setFrame(
                    NSRect(x: visible.maxX - size.width, y: visible.maxY - size.height - 40,
                           width: size.width, height: size.height),
                    display: true
                )
                NSApp.activate()
                window.makeKeyAndOrderFront(nil)
            }
        }
    }
}
#endif
