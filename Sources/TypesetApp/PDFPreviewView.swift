// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

import PDFKit
import SwiftUI
import TypesetCore

/// The exact location the user was viewing in the preview: a zoom `scale`
/// (`0` = automatic fit-to-width) plus the top-left of the visible area as a
/// `PDFDestination` (`page` index + `x`/`y` in page coordinates).
struct PreviewViewport: Equatable {
    var scale: Double
    var page: Int
    var x: Double
    var y: Double

    var isMeaningful: Bool { scale > 0 || page > 0 || x != 0 || y != 0 }
}

@MainActor
private func capturePreviewViewport(from pdfView: PDFView) -> PreviewViewport? {
    guard let document = pdfView.document,
          let destination = pdfView.currentDestination,
          let page = destination.page else { return nil }
    let pageIndex = document.index(for: page)
    guard pageIndex != NSNotFound else { return nil }
    let scale = pdfView.autoScales ? 0 : Double(pdfView.scaleFactor)
    return PreviewViewport(
        scale: scale,
        page: pageIndex,
        x: Double(destination.point.x),
        y: Double(destination.point.y)
    )
}

@MainActor
private func applyPreviewViewport(_ viewport: PreviewViewport, to pdfView: PDFView, document: PDFDocument) {
    guard let page = document.page(at: min(max(0, viewport.page), max(0, document.pageCount - 1))) else { return }
    if viewport.scale > 0 {
        pdfView.autoScales = false
        let scale = min(max(CGFloat(viewport.scale), pdfView.minScaleFactor), pdfView.maxScaleFactor)
        if scale.isFinite, scale > 0 {
            pdfView.scaleFactor = scale
        }
    } else {
        pdfView.autoScales = true
    }
    pdfView.go(to: PDFDestination(page: page, at: CGPoint(x: viewport.x, y: viewport.y)))
}

#if os(macOS)
struct PDFPreviewView: NSViewRepresentable {
    var preview: PDFPreview?
    var revision: Int
    var renderWarmupDelay: TimeInterval
    var restoredViewport: PreviewViewport?
    var onViewportChange: (PreviewViewport) -> Void = { _ in }
    var revealRequest: PreviewRevealRequest? = nil
    /// Set to have the preview and the editor scroll together.
    var scrollSync: PreviewScrollSync? = nil
    var onSeek: (SourceRange) -> Void

    func makeNSView(context: Context) -> BufferedPDFPreviewContainer {
        BufferedPDFPreviewContainer(coordinator: context.coordinator)
    }

    func updateNSView(_ container: BufferedPDFPreviewContainer, context: Context) {
        context.coordinator.update(preview: preview, revision: revision, renderWarmupDelay: renderWarmupDelay, restoredViewport: restoredViewport, onViewportChange: onViewportChange, onSeek: onSeek, scrollSync: scrollSync, in: container)
        context.coordinator.reveal(revealRequest, in: container)
    }

    static func dismantleNSView(_ container: BufferedPDFPreviewContainer, coordinator: Coordinator) {
        coordinator.endScrollSync()
    }
}
#else
struct PDFPreviewView: UIViewRepresentable {
    var preview: PDFPreview?
    var revision: Int
    var renderWarmupDelay: TimeInterval
    var restoredViewport: PreviewViewport?
    var onViewportChange: (PreviewViewport) -> Void = { _ in }
    var revealRequest: PreviewRevealRequest? = nil
    /// Set to have the preview and the editor scroll together.
    var scrollSync: PreviewScrollSync? = nil
    var onSeek: (SourceRange) -> Void

    func makeUIView(context: Context) -> BufferedPDFPreviewContainer {
        BufferedPDFPreviewContainer(coordinator: context.coordinator)
    }

    func updateUIView(_ container: BufferedPDFPreviewContainer, context: Context) {
        context.coordinator.update(preview: preview, revision: revision, renderWarmupDelay: renderWarmupDelay, restoredViewport: restoredViewport, onViewportChange: onViewportChange, onSeek: onSeek, scrollSync: scrollSync, in: container)
        context.coordinator.reveal(revealRequest, in: container)
    }

    static func dismantleUIView(_ container: BufferedPDFPreviewContainer, coordinator: Coordinator) {
        coordinator.endScrollSync()
    }
}
#endif

/// The space, in page points, left below each page of the preview.
private let previewPageGap: CGFloat = 8

extension PDFPreviewView {
    func makeCoordinator() -> Coordinator {
        Coordinator(onSeek: onSeek)
    }

    @MainActor final class Coordinator: NSObject {
        var onSeek: (SourceRange) -> Void
        private var activeData: Data?
        private var activeRevision: Int?
        private var activeSourceRects: [PreviewSourceRect] = []
        /// The newest compile result not yet handed to PDFKit. Overwritten
        /// freely as results stream in; only the latest matters.
        private var pendingData: Data?
        private var pendingRevision: Int?
        private var pendingSourceRects: [PreviewSourceRect] = []
        /// The result currently installed in the off-screen view and warming
        /// up toward the visible swap. Distinct from `pending` so results that
        /// arrive mid-warmup queue behind it instead of resetting it.
        private var preparingData: Data?
        private var preparingDocument: PDFDocument?
        private var preparingRevision: Int?
        private var preparingSourceRects: [PreviewSourceRect] = []
        private var isSwapScheduled = false
        private var isPreparationCycleActive = false
        private var preparationToken = 0
        private var pendingApplyWorkItem: DispatchWorkItem?
        /// Saved preview viewport (zoom + scroll spot) to apply on the first load
        /// after reopening, so the preview comes up exactly where the user left
        /// it rather than at PDFKit's fit-to-width default. Applied once; after
        /// that the live view's position carries forward through the buffer's
        /// recompile anchor.
        private var restoredViewport: PreviewViewport?
        private var hasAppliedViewportRestore = false

        private var handledRevealID: Int?
        /// A reveal asked for before the first document was up.
        private var pendingReveal: PreviewRevealRequest?

        /// The link to the editor while the two scroll together.
        private var scrollSync: PreviewScrollSync?
        private weak var container: BufferedPDFPreviewContainer?

        init(onSeek: @escaping (SourceRange) -> Void) {
            self.onSeek = onSeek
        }

        /// Shows where a place in the source came out on the page: scrolls
        /// the visible document there if it is out of view, and marks the
        /// spot with a circle that fades. Each request is acted on once.
        func reveal(_ request: PreviewRevealRequest?, in container: BufferedPDFPreviewContainer) {
            guard let request, request.id != handledRevealID else { return }
            handledRevealID = request.id
            // A request still held when the view is rebuilt (the split
            // turning over) is old news, not a click.
            guard request.issued.timeIntervalSinceNow > -1 else { return }
            // Off the view update: scrolling reports the viewport upward.
            DispatchQueue.main.async { [weak self, weak container] in
                guard let self, let container else { return }
                self.performReveal(request, in: container)
            }
        }

        private func performReveal(_ request: PreviewRevealRequest, in container: BufferedPDFPreviewContainer) {
            let pdfView = container.activePDFView
            // The pane was only just shown for this (it was hidden, or the
            // phone was showing the source): wait for its document.
            guard pdfView.document != nil, !activeSourceRects.isEmpty else {
                pendingReveal = request
                return
            }
            pendingReveal = nil
            guard let document = pdfView.document,
                  let spot = PreviewSourceLocator.spot(for: request.location, path: request.path, in: activeSourceRects),
                  let page = document.page(at: spot.page) else {
                #if os(macOS)
                NSSound.beep()
                #endif
                return
            }
            let bounds = page.bounds(for: .cropBox)
            let point = CGPoint(x: bounds.minX + spot.x, y: bounds.maxY - spot.y)

            // Leave the view alone when the spot is already comfortably in it.
            let current = pdfView.convert(point, from: page)
            let comfortable = pdfView.bounds.insetBy(dx: min(40, pdfView.bounds.width / 4), dy: min(40, pdfView.bounds.height / 4))
            if !comfortable.contains(current) {
                let margin: CGFloat = 90
                pdfView.go(to: CGRect(x: point.x - margin, y: point.y - margin, width: margin * 2, height: margin * 2), on: page)
            }
            // A turn later, when the scroll has landed.
            DispatchQueue.main.async { [weak container, weak pdfView] in
                guard let container, let pdfView, pdfView === container.activePDFView, pdfView.document === document else { return }
                let viewPoint = pdfView.convert(point, from: page)
                container.flashRevealMarker(at: container.convert(viewPoint, from: pdfView))
            }
        }

        func update(preview: PDFPreview?, revision: Int, renderWarmupDelay: TimeInterval, restoredViewport: PreviewViewport?, onViewportChange: @escaping (PreviewViewport) -> Void, onSeek: @escaping (SourceRange) -> Void, scrollSync: PreviewScrollSync?, in container: BufferedPDFPreviewContainer) {
            self.onSeek = onSeek
            self.restoredViewport = restoredViewport
            // Report the visible view's zoom + scroll spot upward as the user
            // pans and zooms, so the exact location can be persisted.
            container.onViewportChange = onViewportChange
            self.container = container
            if self.scrollSync !== scrollSync {
                self.scrollSync?.detach(preview: self)
                self.scrollSync = scrollSync
            }
            scrollSync?.attach(preview: self)
            container.onUserScroll = { [weak self] in
                self?.scrollSync?.previewDidScroll()
            }

            guard let preview else {
                pendingApplyWorkItem?.cancel()
                pendingApplyWorkItem = nil
                activeData = nil
                activeRevision = nil
                activeSourceRects = []
                pendingData = nil
                pendingRevision = nil
                pendingSourceRects = []
                preparingData = nil
                preparingDocument = nil
                preparingRevision = nil
                preparingSourceRects = []
                isSwapScheduled = false
                isPreparationCycleActive = false
                preparationToken += 1
                container.clear()
                scrollSync?.previewDidChange()
                return
            }

            guard revision != activeRevision,
                  revision != preparingRevision,
                  revision != pendingRevision else { return }

            // Merely stage immutable output while SwiftUI is updating the
            // representable. Constructing and installing the PDF synchronously
            // here can make PDFKit force AppKit layout while NSHostingView is
            // already rendering, producing reentrant-layout warnings and a
            // visible hitch in an otherwise-native text insertion.
            pendingData = preview.data
            pendingRevision = revision
            pendingSourceRects = preview.sourceRects

            // Keep the preview moving while the user types: a result that is
            // already mid-warmup commits on schedule, and the commit chains
            // straight into preparing the newest pending result. Preparation
            // still starts on the next run-loop turn — never inside this
            // SwiftUI update pass.
            startPreparationCycleIfNeeded(in: container, renderWarmupDelay: renderWarmupDelay)
        }

        /// Begins a preparation cycle — parse, install off-screen, warm up,
        /// swap — for the newest pending result, unless one is already
        /// running; the running cycle's commit chains to the next result.
        private func startPreparationCycleIfNeeded(
            in container: BufferedPDFPreviewContainer,
            renderWarmupDelay: TimeInterval
        ) {
            guard !isPreparationCycleActive, pendingRevision != nil else { return }
            isPreparationCycleActive = true
            let workItem = DispatchWorkItem { [weak self, weak container] in
                guard let self, let container else { return }
                self.pendingApplyWorkItem = nil
                self.prepareNextPendingPreview(
                    in: container,
                    renderWarmupDelay: renderWarmupDelay
                )
            }
            pendingApplyWorkItem = workItem
            DispatchQueue.main.async(execute: workItem)
        }

        private func prepareNextPendingPreview(
            in container: BufferedPDFPreviewContainer,
            renderWarmupDelay: TimeInterval
        ) {
            guard let data = pendingData, let revision = pendingRevision else {
                isPreparationCycleActive = false
                return
            }
            let sourceRects = pendingSourceRects
            // Consume the pending slot before parsing: PDF construction may
            // service nested run-loop work, and a result arriving then stages
            // behind this cycle rather than mutating it.
            pendingData = nil
            pendingRevision = nil
            pendingSourceRects = []
            guard let document = PDFDocument(data: data) else {
                isPreparationCycleActive = false
                startPreparationCycleIfNeeded(in: container, renderWarmupDelay: renderWarmupDelay)
                return
            }
            preparingData = data
            preparingDocument = document
            preparingRevision = revision
            preparingSourceRects = sourceRects
            applyStagedPreview(in: container, renderWarmupDelay: renderWarmupDelay)
        }

        private func applyStagedPreview(in container: BufferedPDFPreviewContainer, renderWarmupDelay: TimeInterval) {
            guard let document = preparingDocument else {
                isPreparationCycleActive = false
                return
            }
            container.prepareInactiveView(document: document)

            // Apply the target zoom + scroll to the OFF-SCREEN view *now*,
            // before the warmup delay — not at commit time. Assigning a
            // document leaves PDFKit in `autoScales` mode (the fit-to-width
            // "default" zoom); PDFKit then applies an explicit `scaleFactor`
            // on a *later* display cycle. If we deferred the restore to commit
            // (right before the swap), the swap would reveal the new page at
            // fit-zoom for a frame and then visibly jump to the correct zoom.
            // Restoring here lets the hidden view re-render at the real scale
            // during the warmup window, so the swap is seamless.
            restoreZoom(in: container, document: document)

            // Preparation is serialized: only one document warms up at a time
            // (results arriving meanwhile wait in the pending slot), so this
            // warmup always covers a freshly assigned document and its timer
            // is the only one outstanding. The token still invalidates the
            // commit if the whole preview is torn down before the deadline
            // fires.
            isSwapScheduled = true
            preparationToken += 1
            let currentToken = preparationToken
            container.finishPreparingInactiveView(after: Self.clampedWarmupDelay(renderWarmupDelay)) {
                self.commitStagedPreview(
                    in: container,
                    renderWarmupDelay: renderWarmupDelay,
                    token: currentToken
                )
            }
        }

        #if os(macOS)
        @objc func handleClick(_ recognizer: NSClickGestureRecognizer) {
            guard let container = recognizer.view as? BufferedPDFPreviewContainer else { return }
            seek(from: recognizer.location(in: container), in: container)
        }
        #else
        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let container = recognizer.view as? BufferedPDFPreviewContainer else { return }
            seek(from: recognizer.location(in: container), in: container)
        }
        #endif

        private func restore(_ anchor: PDFPreviewAnchor, in pdfView: PDFView, document: PDFDocument) {
            guard let page = document.page(at: min(anchor.pageIndex, max(0, document.pageCount - 1))) else { return }

            if anchor.autoScales {
                // The visible view was fitting its width; keep the incoming
                // one fitting too. Pinning it to today's scale factor would
                // quietly turn "fit" into a fixed zoom — the page would stop
                // refitting when the pane is resized, and that fixed zoom
                // would be saved as if the user had chosen it.
                pdfView.autoScales = true
            } else {
                pdfView.autoScales = false
                let scale = min(max(anchor.scaleFactor, pdfView.minScaleFactor), pdfView.maxScaleFactor)
                if scale.isFinite, scale > 0 {
                    pdfView.scaleFactor = scale
                }
            }
            pdfView.go(to: PDFDestination(page: page, at: anchor.point))
            anchor.scrollAnchor?.restore(in: pdfView)
        }

        private static func clampedWarmupDelay(_ delay: TimeInterval) -> TimeInterval {
            // Floor at 0.12s: PDFKit tiles the new document asynchronously, so a
            // zero warmup would swap in a not-yet-rendered view (guaranteed white
            // flash). ~120ms is below perception for a preview refresh but enough
            // for a page of tiles.
            min(1, max(0.12, delay.isFinite ? delay : 0.5))
        }

        /// Matches the off-screen (inactive) view's zoom and scroll position to
        /// the currently visible view, so that when it is swapped to the front
        /// it appears at the same place the user was looking — never at PDFKit's
        /// default fit-to-width zoom. Called during preparation (before warmup),
        /// so the off-screen view has time to re-render at the target scale
        /// before it becomes visible.
        private func restoreZoom(in container: BufferedPDFPreviewContainer, document: PDFDocument) {
            let anchor = PDFPreviewAnchor(pdfView: container.activePDFView)
            if let anchor {
                restore(anchor, in: container.inactivePDFView, document: document)
            } else if let firstPage = document.page(at: 0) {
                // No active document yet — this is the first load. If we have a
                // saved viewport, come up exactly there (zoom + spot), which also
                // avoids the fit-to-width default flashing in; otherwise fall back
                // to auto fit-to-width at the top of the first page.
                let pdfView = container.inactivePDFView
                if !hasAppliedViewportRestore,
                   let viewport = restoredViewport, viewport.isMeaningful {
                    applyPreviewViewport(viewport, to: pdfView, document: document)
                } else {
                    pdfView.autoScales = true
                    pdfView.go(to: firstPage)
                }
                hasAppliedViewportRestore = true
            }
        }

        private func commitStagedPreview(
            in container: BufferedPDFPreviewContainer,
            renderWarmupDelay: TimeInterval,
            token: Int
        ) {
            guard isSwapScheduled, preparationToken == token else { return }
            isSwapScheduled = false
            isPreparationCycleActive = false

            // A result that arrived while this one warmed up gets prepared as
            // soon as the swap lands, so the preview keeps advancing during
            // sustained typing instead of waiting for a pause.
            defer {
                startPreparationCycleIfNeeded(in: container, renderWarmupDelay: renderWarmupDelay)
            }

            guard let data = preparingData else { return }

            // The off-screen view was already populated and zoom-restored in
            // `applyStagedPreview`; committing just promotes it to the front.
            activeData = data
            activeRevision = preparingRevision
            activeSourceRects = preparingSourceRects
            preparingData = nil
            preparingDocument = nil
            preparingRevision = nil
            preparingSourceRects = []
            container.showInactiveView(animated: container.hasVisibleDocument)
            // The incoming view was put where the outgoing one was when it
            // began warming up; if the editor has been leading, that may
            // not be where its text is on the new pages.
            scrollSync?.previewDidChange()
            if let pendingReveal {
                self.pendingReveal = nil
                if pendingReveal.issued.timeIntervalSinceNow > -5 {
                    // After the swap's own layout has settled.
                    Task { [weak self, weak container] in
                        try? await Task.sleep(for: .seconds(0.3))
                        guard let self, let container else { return }
                        self.performReveal(pendingReveal, in: container)
                    }
                }
            }
        }

        private func seek(from viewPoint: CGPoint, in pdfView: PDFView) {
            guard let range = sourceRange(at: viewPoint, in: pdfView) else { return }
            scrollSync?.previewDidSeek()
            onSeek(range)
        }

        private func seek(from containerPoint: CGPoint, in container: BufferedPDFPreviewContainer) {
            let pdfView = container.activePDFView
            let viewPoint = pdfView.convert(containerPoint, from: container)
            seek(from: viewPoint, in: pdfView)
        }

        private func sourceRange(at viewPoint: CGPoint, in pdfView: PDFView) -> SourceRange? {
            guard
                let document = pdfView.document,
                let page = pdfView.page(for: viewPoint, nearest: true)
            else { return nil }

            let pageIndex = document.index(for: page)
            guard pageIndex != NSNotFound else { return nil }

            let point = pdfView.convert(viewPoint, to: page)
            let bounds = page.bounds(for: .cropBox)
            let x = Double(point.x - bounds.minX)
            let y = Double(bounds.maxY - point.y)
            let rects = activeSourceRects.filter { $0.page == pageIndex }
            guard !rects.isEmpty else { return nil }

            var best: PreviewSourceRect?
            var bestScore = Double.infinity
            for rect in rects {
                let left = rect.x
                let top = rect.y
                let width = rect.width
                let height = rect.height
                guard (left + top + width + height).isFinite, width > 0, height > 0 else { continue }

                let contains = x >= left - 1 && x <= left + width + 1 && y >= top - 1 && y <= top + height + 1
                let dx = x < left ? left - x : x > left + width ? x - (left + width) : 0
                let dy = y < top ? top - y : y > top + height ? y - (top + height) : 0
                let distance = abs(dy) + abs(dx) * 0.25
                let score = contains ? distance : 1_000 + distance
                if score < bestScore {
                    best = rect
                    bestScore = score
                }
            }

            guard let best else { return nil }
            return best.range
        }
    }
}

extension PDFPreviewView.Coordinator: ScrollSyncPreview {
    /// The view is going away; another one may already have taken its place.
    func endScrollSync() {
        scrollSync?.detach(preview: self)
        scrollSync = nil
    }

    var scrollSyncRects: [PreviewSourceRect] { activeSourceRects }

    var scrollSyncPageHeights: [Double] {
        guard let document = container?.activePDFView.document else { return [] }
        return (0..<document.pageCount).map { index in
            Double(document.page(at: index)?.bounds(for: .cropBox).height ?? 0)
        }
    }

    func scrollSyncSpot() -> PreviewScrollMap.Spot? {
        container?.scrollSyncSpot()
    }

    func scrollSync(to spot: PreviewScrollMap.Spot) {
        container?.scrollSync(to: spot)
    }
}

#if os(macOS)
@MainActor final class BufferedPDFPreviewContainer: NSView, NSGestureRecognizerDelegate {
    private let pdfViews: [PDFView]
    private var activeIndex = 0
    private var presentationRevision = 0
    /// Reports the visible view's viewport (zoom + scroll spot) as the user pans
    /// and zooms, so it can be persisted.
    var onViewportChange: ((PreviewViewport) -> Void)?
    /// Suppresses reports while we programmatically restore/swap, so a transient
    /// position doesn't clobber the saved one.
    var isApplyingViewport = false
    private weak var observedScrollClipView: NSView?
    /// Called when the user scrolls the visible document, as opposed to its
    /// being scrolled for them: what the editor follows.
    var onUserScroll: (() -> Void)?
    private weak var observedScrollView: NSScrollView?
    /// Between the user starting a scroll (a flick, the scroller) and the
    /// scroll view coming to rest.
    private var isUserLiveScrolling = false
    /// True while AppKit is inside this view's `layout()`.
    private var isInLayoutPass = false
    /// The width the preview was last fitted to; zero before the first layout.
    private var fittedWidth: CGFloat = 0
    private var isViewportReportPending = false
    private var lastReportedViewport: PreviewViewport?

    var activePDFView: PDFView { pdfViews[activeIndex] }
    var inactivePDFView: PDFView { pdfViews[1 - activeIndex] }
    var hasVisibleDocument: Bool { activePDFView.document != nil }

    init(coordinator: PDFPreviewView.Coordinator) {
        pdfViews = [Self.makePDFView(), Self.makePDFView()]
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = .clear

        let recognizer = NSClickGestureRecognizer(target: coordinator, action: #selector(PDFPreviewView.Coordinator.handleClick(_:)))
        recognizer.delegate = self
        addGestureRecognizer(recognizer)

        for (index, pdfView) in pdfViews.enumerated() {
            pdfView.frame = bounds
            pdfView.autoresizingMask = [.width, .height]
            pdfView.alphaValue = index == activeIndex ? 1 : 0
            pdfView.isHidden = index != activeIndex
            addSubview(pdfView)
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(pdfViewScaleDidChange(_:)),
                name: Notification.Name.PDFViewScaleChanged,
                object: pdfView
            )
        }
    }

    @objc private func pdfViewScaleDidChange(_ notification: Notification) {
        guard let pdfView = notification.object as? PDFView, pdfView === activePDFView else { return }
        reportViewport()
    }

    /// (Re)observes the active view's scroll so panning is reported, not just
    /// zooming. The PDF's internal clip view posts bounds changes for both.
    func observeActiveScroll() {
        if let old = observedScrollClipView {
            NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: old)
            observedScrollClipView = nil
        }
        if let old = observedScrollView {
            NotificationCenter.default.removeObserver(self, name: NSScrollView.willStartLiveScrollNotification, object: old)
            NotificationCenter.default.removeObserver(self, name: NSScrollView.didEndLiveScrollNotification, object: old)
            observedScrollView = nil
        }
        isUserLiveScrolling = false
        guard let scrollView = activePDFView.documentView?.enclosingScrollView else { return }
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(activeViewDidScroll(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        observedScrollClipView = scrollView.contentView
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(activeViewWillStartLiveScroll(_:)),
            name: NSScrollView.willStartLiveScrollNotification,
            object: scrollView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(activeViewDidEndLiveScroll(_:)),
            name: NSScrollView.didEndLiveScrollNotification,
            object: scrollView
        )
        observedScrollView = scrollView
    }

    @objc private func activeViewDidScroll(_ notification: Notification) {
        reportViewport()
        // A new page size, a zoom, a document swapped in all move the view
        // as well; only the user's own scrolling takes the editor along.
        if !isApplyingViewport, ScrollSyncInput.isUserScroll(in: self, isLiveScrolling: isUserLiveScrolling) {
            onUserScroll?()
        }
    }

    @objc private func activeViewWillStartLiveScroll(_ notification: Notification) {
        if ScrollSyncInput.beginsUserScroll(in: self) {
            isUserLiveScrolling = true
        }
    }

    @objc private func activeViewDidEndLiveScroll(_ notification: Notification) {
        isUserLiveScrolling = false
    }

    // MARK: - NSGestureRecognizerDelegate

    /// PDFKit attaches its own recognizers to the page views underneath us,
    /// among them the Force Touch look-up recognizer
    /// (`NSImmediateActionGestureRecognizer`). Left to its defaults, AppKit
    /// makes our click wait for that recognizer to fail first, and on current
    /// PDFKit a plain click never fails it — so click-to-seek silently never
    /// fired. A click in the preview is a navigation gesture with no competing
    /// meaning, so it neither waits for nor excludes PDFKit's recognizers.
    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldRequireFailureOf otherGestureRecognizer: NSGestureRecognizer) -> Bool {
        false
    }

    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: NSGestureRecognizer) -> Bool {
        true
    }

    // MARK: - First click

    /// Whether a click is acted on even when it lands on a window that
    /// doesn't have the keyboard. In the preview's own window it nearly
    /// always does: each click there moves the caret and hands the keyboard
    /// straight back to the document window. AppKit spends such a click on
    /// bringing the window forward unless the view under it accepts first
    /// mouse, which would make every jump to the source take two.
    private var claimsFirstClick: Bool {
        window is DetachedPreviewWindow
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        claimsFirstClick
    }

    /// The view under a click is one of PDFKit's, and it is the one AppKit
    /// asks about first mouse. So for the mouse-down that would otherwise
    /// only activate the window, this view stands in as the one hit: the
    /// click recognizer attached to it then sees the click like any other.
    /// Scrolling, and every click once the window has the keyboard, still
    /// goes to PDFKit.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        guard hit != nil, hit !== self, claimsFirstClick,
              let window, !window.isKeyWindow,
              let event = NSApp.currentEvent,
              event.type == .leftMouseDown, event.window === window
        else { return hit }
        return self
    }

    private func reportViewport() {
        guard !isApplyingViewport, !isViewportReportPending else { return }
        isViewportReportPending = true
        // PDFKit posts scale and bounds notifications from inside its layout
        // pass. Never feed those directly into SwiftUI state; doing so can make
        // the hosting view start another layout before the current one finishes.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isViewportReportPending = false
            guard !self.isApplyingViewport,
                  let viewport = capturePreviewViewport(from: self.activePDFView),
                  viewport != self.lastReportedViewport
            else { return }
            self.lastReportedViewport = viewport
            self.onViewportChange?(viewport)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func clear() {
        for (index, pdfView) in pdfViews.enumerated() {
            pdfView.document = nil
            pdfView.alphaValue = index == activeIndex ? 1 : 0
            pdfView.isHidden = index != activeIndex
        }
    }

    func prepareInactiveView(document: PDFDocument?) {
        presentationRevision += 1
        let pdfView = inactivePDFView
        // Near-invisible, not hidden: Core Animation still composites (so PDFKit
        // tiles and lays out during the warmup), but the staged document can't
        // bleed through the front view's transparent page-break gaps — both
        // views draw no background, so an alpha-1 view below IS visible around
        // the pages, which read as the preview updating instantly.
        pdfView.alphaValue = 0.02
        pdfView.isHidden = false
        addSubview(pdfView, positioned: .below, relativeTo: activePDFView)
        pdfView.frame = bounds
        pdfView.document = document
        layoutPDFView(pdfView)
    }

    func finishPreparingInactiveView(after delay: TimeInterval, _ completion: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.layoutPDFView(self.inactivePDFView)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self else { return }
                self.layoutPDFView(self.inactivePDFView)
                completion()
            }
        }
    }

    func showInactiveView(animated: Bool) {
        isApplyingViewport = true
        let oldView = activePDFView
        let newView = inactivePDFView
        activeIndex = 1 - activeIndex
        observeActiveScroll()
        presentationRevision += 1
        let currentRevision = presentationRevision
        // The warmup kept the incoming view near-invisible; reveal it fully
        // before the old view above it fades out.
        newView.alphaValue = 1

        let finish: @Sendable () -> Void = { [weak self, oldView, newView] in
            MainActor.assumeIsolated {
                guard let self, self.presentationRevision == currentRevision else { return }
                oldView.alphaValue = 0
                oldView.isHidden = true
                oldView.document = nil
                newView.alphaValue = 1
                newView.isHidden = false
                self.isApplyingViewport = false
            }
        }

        guard animated else {
            finish()
            return
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            context.allowsImplicitAnimation = true
            oldView.animator().alphaValue = 0
        } completionHandler: {
            finish()
        }
    }

    private static func makePDFView() -> PDFView {
        let pdfView = PDFView(frame: .zero)
        configure(pdfView)
        return pdfView
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            self?.relayoutPDFViews()
        }
    }

    override func layout() {
        // Nothing is sized or laid out by hand here. The PDF views follow this
        // view through their autoresizing masks, and AppKit lays each out after
        // its frame changes. Setting their frames from this override resized
        // PDFKit — which lays its document out on the spot — in the middle of
        // the NSHostingView pass that called us, and forcing
        // `layoutSubtreeIfNeeded()` from here re-enters that pass outright.
        isInLayoutPass = true
        defer { isInLayoutPass = false }
        super.layout()
        fitWidthIfResized()
    }

    /// Resizing the window or dragging the divider puts the preview back to
    /// fitting its width, whatever it was zoomed to. The first layout is not
    /// a resize, and keeps the zoom the document was restored with.
    private func fitWidthIfResized() {
        let width = bounds.width
        guard width > 0, width != fittedWidth else { return }
        let isResize = fittedWidth > 0
        fittedWidth = width
        guard isResize else { return }
        // Out of the layout pass: PDFKit lays its document out on the spot.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.bounds.width == width else { return }
            for pdfView in self.pdfViews where !pdfView.autoScales {
                pdfView.autoScales = true
            }
        }
    }

    private func relayoutPDFViews() {
        // Belt and braces for the autoresizing masks: the frames are put right
        // here as well — from a run-loop turn of our own, never from `layout()`.
        guard !isInLayoutPass else { return }
        for pdfView in pdfViews {
            if pdfView.frame != bounds {
                pdfView.frame = bounds
            }
            guard pdfView.document != nil else { continue }
            layoutPDFView(pdfView)
        }
    }

    private func layoutPDFView(_ pdfView: PDFView) {
        Self.configureScrollContainers(in: pdfView)
        pdfView.layoutDocumentView()
        // The callers all run from the main queue, which a run loop nested
        // inside a layout pass also drains (PDFKit spins one while parsing).
        // Forcing layout on a view that is mid-layout is the reentrancy AppKit
        // warns about, so leave it to the pass already under way.
        if isInLayoutPass {
            pdfView.needsLayout = true
        } else {
            pdfView.layoutSubtreeIfNeeded()
        }
        Self.configureScrollContainers(in: pdfView)
    }

    private static func configure(_ pdfView: PDFView) {
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        // Pages run edge to edge, with only a gap below each one to tell it
        // from the next. Not `pageBreakMargins = .zero`: zero-size break
        // geometry once fed PDFKit's Metal renderer degenerate draws
        // (instanceCount 0) that crashed under API validation when
        // pinch-zooming.
        pdfView.displaysPageBreaks = true
        pdfView.pageBreakMargins = NSEdgeInsets(top: 0, left: 0, bottom: previewPageGap, right: 0)
        pdfView.pageShadowsEnabled = false
        pdfView.autoScales = true
        pdfView.minScaleFactor = 0.25
        pdfView.maxScaleFactor = 5
        pdfView.backgroundColor = .clear
    }

    private static func configureScrollContainers(in view: NSView) {
        if let scrollView = view as? NSScrollView {
            scrollView.drawsBackground = false
            scrollView.borderType = .noBorder
            scrollView.automaticallyAdjustsContentInsets = false
            scrollView.contentInsets = NSEdgeInsetsZero
            scrollView.scrollerInsets = NSEdgeInsetsZero
        }

        for subview in view.subviews {
            configureScrollContainers(in: subview)
        }
    }
}
#else
/// The preview never needs `PDFView` itself as a responder — tap-to-seek is a
/// gesture recognizer on the surrounding container — so it refuses the role.
/// PDFKit's internal document view still claims it on every document swap;
/// see `PreviewDocumentSwap`.
@MainActor private final class FocusPreservingPDFView: PDFView {
    override var canBecomeFirstResponder: Bool { false }
    override func becomeFirstResponder() -> Bool { false }
}

/// The span in which the preview hands PDFKit a document or lays it out.
/// Assigning a document makes PDFKit add a fresh internal `PDFDocumentView`,
/// which UIKit promotes to first responder as it joins the window — beyond
/// the reach of `FocusPreservingPDFView`'s refusal. That resigns the editor,
/// and with a software keyboard up (a split view on iPad or an unfolded
/// iPhone) the keyboard drops and comes back on every preview update. The
/// editor declines to resign while a swap is in progress, so PDFKit's claim
/// simply fails.
@MainActor enum PreviewDocumentSwap {
    private static var depth = 0

    static var isInProgress: Bool { depth > 0 }

    static func perform(_ body: () -> Void) {
        depth += 1
        defer { depth -= 1 }
        body()
    }
}

@MainActor private func pdfInternalScrollView(in view: UIView) -> UIScrollView? {
    if let scrollView = view as? UIScrollView { return scrollView }
    for subview in view.subviews {
        if let scrollView = pdfInternalScrollView(in: subview) { return scrollView }
    }
    return nil
}

@MainActor final class BufferedPDFPreviewContainer: UIView {
    private let pdfViews: [PDFView]
    /// The width the preview was last fitted to; zero before the first layout.
    private var fittedWidth: CGFloat = 0
    private var activeIndex = 0
    private var presentationRevision = 0
    /// Reports the visible view's viewport (zoom + scroll spot) as the user pans
    /// and zooms, so it can be persisted.
    var onViewportChange: ((PreviewViewport) -> Void)?
    /// Suppresses reports while we programmatically restore/swap.
    var isApplyingViewport = false
    /// Called when the user scrolls the visible document, as opposed to its
    /// being scrolled for them: what the editor follows.
    var onUserScroll: (() -> Void)?
    private var scrollObservation: NSKeyValueObservation?
    private var isViewportReportPending = false
    private var lastReportedViewport: PreviewViewport?

    var activePDFView: PDFView { pdfViews[activeIndex] }
    var inactivePDFView: PDFView { pdfViews[1 - activeIndex] }
    var hasVisibleDocument: Bool { activePDFView.document != nil }

    init(coordinator: PDFPreviewView.Coordinator) {
        pdfViews = [Self.makePDFView(), Self.makePDFView()]
        super.init(frame: .zero)
        backgroundColor = .clear

        let recognizer = UITapGestureRecognizer(target: coordinator, action: #selector(PDFPreviewView.Coordinator.handleTap(_:)))
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        addGestureRecognizer(recognizer)

        for (index, pdfView) in pdfViews.enumerated() {
            pdfView.frame = bounds
            pdfView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            pdfView.alpha = index == activeIndex ? 1 : 0
            pdfView.isHidden = index != activeIndex
            addSubview(pdfView)
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(pdfViewScaleDidChange(_:)),
                name: Notification.Name.PDFViewScaleChanged,
                object: pdfView
            )
        }
    }

    @objc private func pdfViewScaleDidChange(_ notification: Notification) {
        guard let pdfView = notification.object as? PDFView, pdfView === activePDFView else { return }
        reportViewport()
    }

    /// (Re)observes the active view's internal scroll view so panning is
    /// reported, not just zooming.
    func observeActiveScroll() {
        scrollObservation?.invalidate()
        scrollObservation = nil
        guard let scrollView = pdfInternalScrollView(in: activePDFView) else { return }
        scrollObservation = scrollView.observe(\.contentOffset, options: []) { [weak self] scrollView, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reportViewport()
                // Only a finger takes the editor along: the view also moves
                // when it is zoomed, resized or given a new document.
                if !self.isApplyingViewport, !scrollView.isZooming,
                   scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating {
                    self.onUserScroll?()
                }
            }
        }
    }

    private func reportViewport() {
        guard !isApplyingViewport, !isViewportReportPending else { return }
        isViewportReportPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isViewportReportPending = false
            guard !self.isApplyingViewport,
                  let viewport = capturePreviewViewport(from: self.activePDFView),
                  viewport != self.lastReportedViewport
            else { return }
            self.lastReportedViewport = viewport
            self.onViewportChange?(viewport)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func clear() {
        for (index, pdfView) in pdfViews.enumerated() {
            pdfView.document = nil
            pdfView.alpha = index == activeIndex ? 1 : 0
            pdfView.isHidden = index != activeIndex
        }
    }

    func prepareInactiveView(document: PDFDocument?) {
        presentationRevision += 1
        let pdfView = inactivePDFView
        let previousResponder = window?.findFirstResponderInTree
        // Near-invisible, not hidden — still composited (so PDFKit tiles during
        // warmup) but the staged document can't bleed through the front view's
        // transparent page-break gaps. See the macOS container's note.
        pdfView.alpha = 0.02
        pdfView.isHidden = false
        PreviewDocumentSwap.perform {
            insertSubview(pdfView, belowSubview: activePDFView)
            pdfView.frame = bounds
            pdfView.document = document
            layoutPDFView(pdfView)
        }
        Self.restoreFirstResponder(previousResponder, attemptsRemaining: 4)
    }

    func finishPreparingInactiveView(after delay: TimeInterval, _ completion: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.layoutPDFView(self.inactivePDFView)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self else { return }
                self.layoutPDFView(self.inactivePDFView)
                completion()
            }
        }
    }

    func showInactiveView(animated: Bool) {
        isApplyingViewport = true
        let oldView = activePDFView
        let newView = inactivePDFView
        activeIndex = 1 - activeIndex
        observeActiveScroll()
        presentationRevision += 1
        let currentRevision = presentationRevision
        // The warmup kept the incoming view near-invisible; reveal it fully
        // before the old view above it fades out.
        newView.alpha = 1
        let previousResponder = window?.findFirstResponderInTree

        let finish: @Sendable () -> Void = { [weak self, oldView, newView] in
            MainActor.assumeIsolated {
                guard let self, self.presentationRevision == currentRevision else { return }
                oldView.alpha = 0
                oldView.isHidden = true
                oldView.document = nil
                newView.alpha = 1
                newView.isHidden = false
                self.isApplyingViewport = false
                Self.restoreFirstResponder(previousResponder, attemptsRemaining: 4)
            }
        }

        guard animated else {
            finish()
            return
        }

        UIView.animate(withDuration: 0.12, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            oldView.alpha = 0
        } completion: { _ in
            finish()
        }
    }

    /// Re-claims first responder for the view that owned it before a PDF
    /// document swap. Setting `pdfView.document` (and the surrounding
    /// re-parenting / layout work) on iOS resigns first responder on the
    /// previously-focused view — typically the editor's `UITextView` —
    /// without us touching focus ourselves. Restoring on the next run-loop
    /// cycle lets PDFKit's responder mutation settle before we put the
    /// caret back where the user left it. Retries handle the case where
    /// PDFKit's claim arrives asynchronously over a couple of runloops.
    private static func restoreFirstResponder(_ responder: UIResponder?, attemptsRemaining: Int) {
        guard let responder, attemptsRemaining > 0 else { return }
        DispatchQueue.main.async { [weak responder] in
            guard let responder else { return }
            if responder.isFirstResponder { return }
            if responder.canBecomeFirstResponder, responder.becomeFirstResponder() { return }
            restoreFirstResponder(responder, attemptsRemaining: attemptsRemaining - 1)
        }
    }

    private static func makePDFView() -> PDFView {
        let pdfView = FocusPreservingPDFView(frame: .zero)
        configure(pdfView)
        return pdfView
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            self?.relayoutPDFViews()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // A change of width (rotation, a resized window, the divider) puts
        // the preview back to fitting its width. The first layout is not a
        // resize, and keeps the zoom the document was restored with.
        let width = bounds.width
        if width > 0, width != fittedWidth {
            if fittedWidth > 0 {
                for pdfView in pdfViews where !pdfView.autoScales {
                    pdfView.autoScales = true
                }
            }
            fittedWidth = width
        }
        relayoutPDFViews()
    }

    private func relayoutPDFViews() {
        for pdfView in pdfViews {
            pdfView.frame = bounds
            guard pdfView.document != nil else { continue }
            layoutPDFView(pdfView)
        }
    }

    private func layoutPDFView(_ pdfView: PDFView) {
        PreviewDocumentSwap.perform {
            Self.configureScrollContainers(in: pdfView)
            pdfView.layoutDocumentView()
            pdfView.layoutIfNeeded()
            Self.configureScrollContainers(in: pdfView)
        }
    }

    private static func configure(_ pdfView: PDFView) {
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        // Pages run edge to edge, with only a gap below each one — see the
        // macOS configure() note on why the margins are not all zero.
        pdfView.displaysPageBreaks = true
        pdfView.pageBreakMargins = UIEdgeInsets(top: 0, left: 0, bottom: previewPageGap, right: 0)
        pdfView.pageShadowsEnabled = false
        pdfView.autoScales = true
        pdfView.minScaleFactor = 0.25
        pdfView.maxScaleFactor = 5
        pdfView.backgroundColor = .clear
    }

    private static func configureScrollContainers(in view: UIView) {
        if let scrollView = view as? UIScrollView {
            scrollView.backgroundColor = .clear
            scrollView.contentInset = .zero
            scrollView.scrollIndicatorInsets = .zero
            scrollView.contentInsetAdjustmentBehavior = .never
        }

        for subview in view.subviews {
            configureScrollContainers(in: subview)
        }
    }
}

@MainActor private extension UIView {
    /// Walks the view hierarchy rooted at `self` to find the current first
    /// responder. Used to cache the focused editor view before a PDF
    /// document swap, so we can put focus back afterwards.
    var findFirstResponderInTree: UIResponder? {
        if isFirstResponder { return self }
        for subview in subviews {
            if let responder = subview.findFirstResponderInTree {
                return responder
            }
        }
        return nil
    }
}
#endif

@MainActor private struct PDFPreviewAnchor {
    var pageIndex: Int
    var point: CGPoint
    var scaleFactor: CGFloat
    /// Whether the view was fitting the page to its width rather than showing
    /// a zoom the user set.
    var autoScales: Bool
    var scrollAnchor: PDFScrollAnchor?

    init?(pdfView: PDFView) {
        guard
            let document = pdfView.document,
            let page = pdfView.page(for: CGPoint(x: pdfView.bounds.midX, y: pdfView.bounds.midY), nearest: true) ?? pdfView.currentPage
        else { return nil }

        let pageIndex = document.index(for: page)
        guard pageIndex != NSNotFound else { return nil }
        self.pageIndex = pageIndex
        self.point = pdfView.convert(CGPoint(x: pdfView.bounds.midX, y: pdfView.bounds.midY), to: page)
        self.scaleFactor = pdfView.scaleFactor
        self.autoScales = pdfView.autoScales
        self.scrollAnchor = PDFScrollAnchor(pdfView: pdfView)
    }
}

#if os(macOS)
@MainActor private struct PDFScrollAnchor {
    var origin: CGPoint
    var contentSize: CGSize

    init?(pdfView: PDFView) {
        guard
            let scrollView = pdfView.documentView?.enclosingScrollView,
            let documentView = scrollView.documentView
        else { return nil }
        origin = scrollView.contentView.bounds.origin
        contentSize = documentView.bounds.size
    }

    func restore(in pdfView: PDFView) {
        guard
            let scrollView = pdfView.documentView?.enclosingScrollView,
            let documentView = scrollView.documentView
        else { return }

        let target = Self.scaledOrigin(
            origin,
            from: contentSize,
            to: documentView.bounds.size,
            viewportSize: scrollView.contentView.bounds.size
        )
        scrollView.contentView.scroll(to: target)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private static func scaledOrigin(_ origin: CGPoint, from oldSize: CGSize, to newSize: CGSize, viewportSize: CGSize) -> CGPoint {
        let maxOldX = max(0, oldSize.width - viewportSize.width)
        let maxOldY = max(0, oldSize.height - viewportSize.height)
        let maxNewX = max(0, newSize.width - viewportSize.width)
        let maxNewY = max(0, newSize.height - viewportSize.height)
        let xRatio = maxOldX > 0 ? origin.x / maxOldX : 0
        let yRatio = maxOldY > 0 ? origin.y / maxOldY : 0
        return CGPoint(
            x: min(maxNewX, max(0, maxNewX * xRatio)),
            y: min(maxNewY, max(0, maxNewY * yRatio))
        )
    }
}
#else
@MainActor private struct PDFScrollAnchor {
    var offset: CGPoint
    var contentSize: CGSize

    init?(pdfView: PDFView) {
        guard let scrollView = Self.scrollView(in: pdfView) else { return nil }
        offset = scrollView.contentOffset
        contentSize = scrollView.contentSize
    }

    func restore(in pdfView: PDFView) {
        guard let scrollView = Self.scrollView(in: pdfView) else { return }
        let target = Self.scaledOffset(
            offset,
            from: contentSize,
            to: scrollView.contentSize,
            viewportSize: scrollView.bounds.size
        )
        scrollView.setContentOffset(target, animated: false)
    }

    private static func scaledOffset(_ offset: CGPoint, from oldSize: CGSize, to newSize: CGSize, viewportSize: CGSize) -> CGPoint {
        let maxOldX = max(0, oldSize.width - viewportSize.width)
        let maxOldY = max(0, oldSize.height - viewportSize.height)
        let maxNewX = max(0, newSize.width - viewportSize.width)
        let maxNewY = max(0, newSize.height - viewportSize.height)
        let xRatio = maxOldX > 0 ? offset.x / maxOldX : 0
        let yRatio = maxOldY > 0 ? offset.y / maxOldY : 0
        return CGPoint(
            x: min(maxNewX, max(0, maxNewX * xRatio)),
            y: min(maxNewY, max(0, maxNewY * yRatio))
        )
    }

    @MainActor private static func scrollView(in view: UIView) -> UIScrollView? {
        if let scrollView = view as? UIScrollView {
            return scrollView
        }
        for subview in view.subviews {
            if let scrollView = scrollView(in: subview) {
                return scrollView
            }
        }
        return nil
    }
}
#endif

/// Asks the preview to show where a place in the source came out on the page.
/// A new `id` is a new request, so the same place can be asked for twice.
struct PreviewRevealRequest: Equatable {
    var id: Int
    var path: String
    /// A UTF-16 offset into the file at `path`.
    var location: Int
    var issued = Date()
}

extension BufferedPDFPreviewContainer {
    /// Marks a point of the preview with a translucent circle in the accent
    /// colour: it closes in on the spot, holds for a beat and fades. Drawn
    /// over the PDF views, and takes no clicks.
    func flashRevealMarker(at point: CGPoint) {
        #if os(macOS)
        guard let host = layer else { return }
        let accent = NSColor.controlAccentColor
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #else
        let host = layer
        let accent: UIColor = tintColor ?? .systemBlue
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        #endif
        let radius: CGFloat = 22
        let marker = CAShapeLayer()
        marker.bounds = CGRect(x: 0, y: 0, width: radius * 2, height: radius * 2)
        marker.position = point
        marker.path = CGPath(ellipseIn: marker.bounds, transform: nil)
        marker.fillColor = accent.withAlphaComponent(0.28).cgColor
        marker.strokeColor = accent.withAlphaComponent(0.85).cgColor
        marker.lineWidth = 1.5
        marker.contentsScale = host.contentsScale
        marker.zPosition = 1_000
        // Invisible once the animation ends, until it is taken away.
        marker.opacity = 0
        host.addSublayer(marker)

        let duration: CFTimeInterval = 1.3
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 1, 0]
        fade.keyTimes = [0, 0.12, 0.62, 1]
        fade.duration = duration
        CATransaction.begin()
        CATransaction.setCompletionBlock { marker.removeFromSuperlayer() }
        marker.add(fade, forKey: "fade")
        if !reduceMotion {
            let closeIn = CAKeyframeAnimation(keyPath: "transform.scale")
            closeIn.values = [2.6, 1, 1]
            closeIn.keyTimes = [0, 0.25, 1]
            closeIn.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .linear)]
            closeIn.duration = duration
            marker.add(closeIn, forKey: "closeIn")
        }
        CATransaction.commit()
    }
}

// MARK: - Scrolling with the editor

extension BufferedPDFPreviewContainer {
    /// The spot on the pages at the line the preview is matched by.
    func scrollSyncSpot() -> PreviewScrollMap.Spot? {
        let pdfView = activePDFView
        guard let document = pdfView.document, let geometry = scrollSyncGeometry() else { return nil }
        let viewPoint = geometry.viewPoint(atPosition: CGFloat(geometry.viewport.referencePosition), in: pdfView)
        guard let page = pdfView.page(for: viewPoint, nearest: true) else { return nil }
        let index = document.index(for: page)
        guard index != NSNotFound else { return nil }
        let bounds = page.bounds(for: .cropBox)
        let pagePoint = pdfView.convert(viewPoint, to: page)
        // Between two pages the nearest one answers, at its edge.
        return PreviewScrollMap.Spot(page: index, y: Double(min(max(0, bounds.maxY - pagePoint.y), bounds.height)))
    }

    /// Scrolls for `spot` to be at that line.
    func scrollSync(to spot: PreviewScrollMap.Spot) {
        let pdfView = activePDFView
        guard let document = pdfView.document, document.pageCount > 0,
              let page = document.page(at: min(max(0, spot.page), document.pageCount - 1)),
              let geometry = scrollSyncGeometry() else { return }
        let bounds = page.bounds(for: .cropBox)
        let pagePoint = CGPoint(x: bounds.midX, y: bounds.maxY - CGFloat(spot.y))
        let position = geometry.position(ofViewPoint: pdfView.convert(pagePoint, from: page), in: pdfView)
        geometry.scroll(toOffset: CGFloat(geometry.viewport.offset(forReferencePosition: Double(position))))
    }

    #if os(macOS)
    /// PDFKit's own scroll view, measured from the top of the document
    /// whichever way up its coordinates run.
    private struct ScrollSyncGeometry {
        var scrollView: NSScrollView
        /// The whole document, in the clip view's coordinates.
        var content: CGRect

        private var clipView: NSClipView { scrollView.contentView }

        var viewport: ScrollSyncViewport {
            let bounds = clipView.bounds
            return ScrollSyncViewport(
                offset: Double(clipView.isFlipped ? bounds.minY - content.minY : content.maxY - bounds.maxY),
                length: Double(bounds.height),
                contentLength: Double(content.height)
            )
        }

        func viewPoint(atPosition position: CGFloat, in pdfView: PDFView) -> CGPoint {
            let y = clipView.isFlipped ? content.minY + position : content.maxY - position
            return pdfView.convert(CGPoint(x: clipView.bounds.midX, y: y), from: clipView)
        }

        func position(ofViewPoint point: CGPoint, in pdfView: PDFView) -> CGFloat {
            let y = clipView.convert(point, from: pdfView).y
            return clipView.isFlipped ? y - content.minY : content.maxY - y
        }

        func scroll(toOffset offset: CGFloat) {
            let bounds = clipView.bounds
            let y = clipView.isFlipped ? content.minY + offset : content.maxY - offset - bounds.height
            guard abs(y - bounds.minY) > 0.5 else { return }
            clipView.scroll(to: CGPoint(x: bounds.minX, y: y))
            scrollView.reflectScrolledClipView(clipView)
        }
    }

    private func scrollSyncGeometry() -> ScrollSyncGeometry? {
        guard let scrollView = activePDFView.documentView?.enclosingScrollView,
              let documentView = scrollView.documentView else { return nil }
        let content = documentView.frame
        guard content.height > 0, scrollView.contentView.bounds.height > 0 else { return nil }
        return ScrollSyncGeometry(scrollView: scrollView, content: content)
    }
    #else
    /// PDFKit's own scroll view. Its bounds are in the coordinates of its
    /// content, zoomed as shown.
    private struct ScrollSyncGeometry {
        var scrollView: UIScrollView

        var viewport: ScrollSyncViewport {
            let inset = scrollView.adjustedContentInset
            return ScrollSyncViewport(
                offset: Double(scrollView.contentOffset.y + inset.top),
                length: Double(scrollView.bounds.height - inset.top - inset.bottom),
                contentLength: Double(scrollView.contentSize.height)
            )
        }

        func viewPoint(atPosition position: CGFloat, in pdfView: PDFView) -> CGPoint {
            pdfView.convert(CGPoint(x: scrollView.bounds.midX, y: position), from: scrollView)
        }

        func position(ofViewPoint point: CGPoint, in pdfView: PDFView) -> CGFloat {
            scrollView.convert(point, from: pdfView).y
        }

        func scroll(toOffset offset: CGFloat) {
            let y = offset - scrollView.adjustedContentInset.top
            guard abs(y - scrollView.contentOffset.y) > 0.5 else { return }
            scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: y), animated: false)
        }
    }

    private func scrollSyncGeometry() -> ScrollSyncGeometry? {
        guard let scrollView = pdfInternalScrollView(in: activePDFView),
              scrollView.contentSize.height > 0, scrollView.bounds.height > 0 else { return nil }
        return ScrollSyncGeometry(scrollView: scrollView)
    }
    #endif
}
