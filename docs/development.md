# Working on Typeset

[![CI](https://github.com/twarge/typeset/actions/workflows/ci.yml/badge.svg)](https://github.com/twarge/typeset/actions/workflows/ci.yml)

Typeset uses SwiftUI’s `DocumentGroup` to read and write `.typeset` packages on macOS, iOS and visionOS. Each package is a directory containing Typst source files, images and other assets. The README also serves as the app page on [twarge.com/typeset](https://twarge.com/typeset).

## License

Typeset uses the Apache License 2.0. See [LICENSE](../LICENSE).

## Workspace

The sidebar lists files, headings, figures and references and supports search across files. The editor uses Typst’s language tooling for syntax highlighting, completion, inline diagnostics, function help, go to definition, rename, formatting and find and replace.

PDFKit displays the compiled PDF beside the editor. On macOS, choose View > Preview in Separate Window to move it to its own window. Scrolling stays in sync in either layout. To turn it off, use the toolbar link button, View > Scroll Code and Preview Together or Settings.

## Typst Integration

The Rust crate in `Vendor/typeset-lang-ffi` exposes the compiler and language tools from the `Vendor/typst` Git submodule through a C interface. Xcode builds the crate into `Vendor/TypesetLang.xcframework`. Both macOS and iOS link it through `TypesetCore`, so preview, PDF export, Shortcuts and the macOS Service all compile in-process without a helper or a separate `typst` executable.

### Package lookup

Typeset keeps local packages and its cache under `Application Support/Typeset/Typst/Packages` in the app container. As in the Typst CLI, `#import "@preview/package:version"` checks local packages first. If the package is missing from both directories, Typeset downloads it from Typst Universe and caches it.

New documents render offline because Typeset copies the sample’s packages and their dependencies from `Resources/TypstPackages` into the cache before the first compile. Run `Scripts/fetch-bundled-packages.sh` after changing the sample’s imports.

Typeset ships each package as published, under its own license (LGPL-3.0-or-later for CeTZ). `Resources/Acknowledgements/TypstPackages-NOTICE.txt` lists licenses and source links. Settings > Typst Packages shows this information for each installed package. Replacing a package there puts the modified copy in the local directory so it takes precedence over the cached version.

## Draw Symbol

Draw Symbol finds a Typst symbol from a rough sketch of it. On the Mac, iPad and Apple Vision Pro, a toolbar button opens a popover to sketch in (`DrawSymbolView.swift`). In compact width the same button puts a sketch pad in the keyboard's place (`SketchKeyboard+iOS.swift`).

`SymbolSketchMatcher` compares the sketch with the centerline of each symbol in `Resources/Symbols/symbols.json`. Three things count, none of which depends on the order or direction of the strokes:

- How far the lines are from each other, once the symbol is stretched and sheared to fit.
- How the drawing hangs together (`StrokeTopology`): how far apart its pieces are and how large the holes it encloses. A small gap where a circle should close hardly counts.
- For a sketch that is one open line, such as Σ or ⊂, how it runs from end to end (`StrokePath`). This finds a symbol drawn badly out of proportion.

`TypstInsertion` then writes the match to suit the caret: `theta` in an equation, `$theta$` in prose, or the character itself in a string or raw text.

Run `make symbols` after updating Typst to regenerate `symbols.json`. The names come from the `codex` crate and the shapes from New Computer Modern Math, both read from Cargo's registry, so build the Rust crate first. The script also lists the common symbols that win a near tie.

On iPad and Mac, the popover can also read a whole handwritten equation (`EquationReader.swift`). Apple's on-device model reads the drawing as LaTeX, `LaTeXMathConverter` turns that into Typst, and Typeset compiles the result before offering it. The option appears only where Apple Intelligence is available.

With part of an equation selected, the popover opens with it written out, ready to change:

- `MathExpression` widens the selection to a whole expression and collects the definitions it may use.
- `EquationHandwriting` turns Typst's layout of it into pen strokes. Letters and digits are Hershey's single-line ones (`HersheyGlyphs.swift`, written by `Scripts/generate-handwriting-font.py`). For any other symbol, `GlyphCenterline` thins the glyph itself.
- `InkCanvas.swift` is the canvas, with a view for each platform to feed it. Its strokes are points, which `StrokeEraser` cuts where the eraser passes.
- `EquationReader` reads the strokes both before and after the change, and `MathSourceMerge` applies only the difference to the source. What the model misreads both times, such as a bold letter, stays as it was written.

Code typed under the drawing is written out the same way (`EquationSketchView.swift`).

An equation leaves the popover as a PDF and an SVG with its code inside, by dragging or copying (`EquationTransfer.swift`):

- `EquationCode` is what they carry: a complete Typst file, attached to the PDF as `equation.typ` and kept in the SVG's `<metadata>`. The document's definitions go along only if the equation needs them.
- Between Typeset's own windows the code travels as `com.twarge.typeset.equation`. No plain text is offered, since many apps would take that over the picture.
- The editor inserts the code of an equation dropped or pasted into it. The popover writes one out by hand, and also takes Typst or LaTeX as text. On the Mac, an equation file dropped from Finder is still imported as a figure.

## System Integration

The `Compile Typst` App Intent takes source text and returns a PDF file, including on iOS. On macOS, other apps can pass Typst text to the `Compile Typst to PDF` Service on a pasteboard and read back PDF data. Calcium’s Typeset PDF command uses this Service when Typeset is installed.

- **Extensions (macOS):** `TypesetQuickLook` previews documents, `TypesetThumbnail` draws the first page as the Finder icon, and `TypesetSpotlight` gives Spotlight the text inside a package.
- **Shortcuts:** `Intents.swift` and `DocumentIntents.swift` offer Compile Typst, Export Typst File as PDF and Create Typst File, plus a Focus filter that turns on distraction-free mode.
- **Printing and sharing:** File > Print and, on macOS, File > Share PDF compile to a temporary PDF first (`DocumentOutput.swift`).
- **Writing Tools:** limited to the prose ranges the language service reports, so markup is never rewritten (`SystemTextSupport.swift`).
- **Settings sync:** `SettingsSync.swift` mirrors a fixed list of preferences through iCloud's key-value store. This needs the `ubiquity-kvstore-identifier` entitlement, so a signed build needs the iCloud capability on its App ID.
- **iCloud Drive folder:** the app declares a public container (`iCloud.com.twarge.app.typeset`, shown as "Typeset" in iCloud Drive) in `NSUbiquitousContainers` and its entitlements. Nothing in the code depends on it; documents can still live anywhere. The folder appears only after a build with a higher `CFBundleVersion` has run.
- **Diagnostics:** MetricKit crash and hang reports are kept as JSON under `Application Support/Typeset/Diagnostics`.
- **Localisation:** user-facing strings are collected in `Resources/Localizable.xcstrings`. Xcode updates it on each build; English is the only language so far.

## Preview Architecture

### Rendering and navigation

`TypstRenderer.previewPDF(package:)` returns a `PDFPreview` containing PDF data and `sourceRects`. For each glyph, shape and image, `render_source_rects` in `Vendor/typeset-lang-ffi` reads the compiler’s laid-out frames and pairs a rectangle on the page with the source range that produced it.

`PDFPreviewView` uses two `PDFView` instances to prevent flashes and jumps as you type. It loads the new PDF into the hidden view, copies the visible view’s zoom and scroll position, then waits for the warm-up delay before swapping views. The delay gives PDFKit time to draw the new pages.

- Click the PDF to look up a `SourceRange` in the rectangles. `TypesetWorkspaceView` selects the corresponding file and range in the editor.
- ⌘-click the source to have `PreviewSourceLocator` find the rectangle for that offset. The preview scrolls to it and marks the spot.

### Synchronized scrolling

`PreviewScrollMap` in `TypesetCore` groups the rectangles into lines. It keeps lines whose page positions follow source order, skipping out-of-order content such as the outline, running headers and footnotes. It treats a multicolumn page as a single unit.

The map interpolates between these positions in either direction. It normally aligns the centers of the views. Near the start or end of the document, the alignment point shifts toward the top or bottom so both views reach the edge together.

`PreviewScrollSync` connects the scroll views directly to keep trackpad events out of SwiftUI state. Each view reports only user-initiated scrolling, so the follower’s updates don’t feed back into the leading view. If the editor led the last scroll, the preview realigns with it after compilation.

### Legacy preview

PDFKit displays the PDF directly. Only tests still use the old WebKit pipeline in `TypesetCore`, where `TypstRenderer.preview(package:)` and `PreviewHTMLBuilder` embedded SVG pages in HTML.

## Development

Install `cargo` in rustup’s `~/.cargo/bin` or anywhere on `PATH`. Open `Typeset.xcodeproj` and press Run.

The first build phase of `TypesetCore` builds `TypesetLang.xcframework` from the Rust FFI crate. On the first run it also checks out the pinned `Vendor/typst` submodule and installs the Apple Rust targets.

The Makefile runs `xcodebuild` without overrides.

```sh
make              # Build the macOS app
make ios          # Build for iOS Simulator
make clean        # Clean both platforms
make icons        # Regenerate the checked-in icon artwork
make screenshots  # Regenerate README screenshots
make symbols      # Regenerate the shapes Draw Symbol matches
```

See [Screenshots](#screenshots) for capture requirements. The App Store workflow (`.github/workflows/appstore.yml`) uses the same `xcodebuild` commands to archive and upload both apps.

The project contains a unified multiplatform `Typeset` app target, the shared
`TypesetCore` framework with its `TypesetCoreTests`, and three macOS
extensions: `TypesetQuickLook`, `TypesetThumbnail` and `TypesetSpotlight`. The
app sources use platform wrappers for AppKit and UIKit so the same workspace
UI is hosted on macOS, iOS and visionOS.

## Screenshots

1. Install ImageMagick with `brew install imagemagick`. For Mac captures, grant Screen Recording permission and unlock the screen. For the iPad equation, turn on Apple Intelligence on the Mac: the simulator uses its model.
2. Run `make screenshots`. Leave the Mac screen undisturbed for a few seconds per capture. `Scripts/screenshots.sh` opens the documents in `Scripts/screenshots/documents` on the Mac and in iPhone and iPad simulators. It captures light and dark appearances and saves the README images as AVIF in [screenshots/](screenshots/).
3. Capture the Finder package screenshot by hand. The script header describes that shot and lists the script options.

Typeset accepts screenshot launch arguments only with `-ScreenshotMode YES`. See `Sources/TypesetApp/ScreenshotMode.swift`.

When the new-document sample in `DocumentPackage.defaultFiles()` changes, copy the updated sample to `Scripts/screenshots/documents/Typeset.typeset`.

Twarge apps share the scripts in `Scripts/screenshots/`. If you edit `kit.sh` in one app, copy the changes to the others.
