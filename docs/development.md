# Working on Typeset

[![CI](https://github.com/twarge/typeset/actions/workflows/ci.yml/badge.svg)](https://github.com/twarge/typeset/actions/workflows/ci.yml)

These notes were the README until the README became Typeset's page on
[twarge.com/typeset](https://twarge.com/typeset).

Typeset is a document-based SwiftUI app for macOS, iOS and visionOS that opens `.typeset` package folders. A package is just a directory with a `.typeset` extension containing one or more Typst source files plus images and other compilation assets.

## License

Typeset's source code is licensed under the Apache License 2.0. See [LICENSE](../LICENSE) for the full license text.

## What Exists

- A shared `TypesetCore` framework and a multiplatform SwiftUI `Typeset` app target.
- `DocumentGroup` support for reading and writing `.typeset` folder packages.
- A sidebar with the package's files, the document outline, figures, references, and search across files.
- A source editor with syntax highlighting, completion, inline diagnostics, function help, go to definition, rename, formatting, and find and replace, all backed by Typst's own language tooling.
- A live preview of the compiled PDF beside the code, drawn with PDFKit. On macOS, View > Preview in Separate Window moves it to a window of its own.
- Jumping between the two: click the preview to put the caret on the source that drew that spot, or ⌘-click the source to see where it came out on the page.
- The code and the preview scroll together, whichever one is being scrolled, in one window or two. The link button in the toolbar, View > Scroll Code and Preview Together, and Settings turn it off.
- PDF export through the embedded Typst compiler.
- The compiler as a system verb: a `Compile Typst` App Intent for Shortcuts
  (source text in, a PDF file out — on iOS too), and a macOS Service,
  `Compile Typst to PDF`, that other apps can call with Typst text on a
  pasteboard and get PDF data back. Calcium's Typeset PDF command uses the
  service when Typeset is installed.
- Typst checked in as a Git submodule at `Vendor/typst`.

## Typst Integration

Typst is compiled into the app. `Vendor/typeset-lang-ffi` is a small Rust crate that wraps the compiler and language tooling from the `Vendor/typst` submodule behind a C interface; the Xcode project builds it into `Vendor/TypesetLang.xcframework`, which `TypesetCore` links on both macOS and iOS. Preview, PDF export, the Shortcuts intent, and the macOS Service all compile through it, so the app runs no helper process and bundles no `typst` binary.

Typeset hands the compiler an app-owned local package directory and package cache directory. That lets `#import "@preview/package:version"` work like it does in the Typst CLI: locally installed packages are checked first, and missing Typst Universe packages are downloaded into Typeset's cache on first use. These directories live under `Application Support/Typeset/Typst/Packages` in the app's container.

The packages the sample document imports, and everything they import in turn, ship in `Resources/TypstPackages` exactly as published and are copied into the cache before the first compile, so a new document renders offline. `Scripts/fetch-bundled-packages.sh` refreshes them; run it after changing the sample document's imports. Each package keeps its own license (CeTZ is LGPL-3.0-or-later), listed with source links in `Resources/Acknowledgements/TypstPackages-NOTICE.txt`. Settings > Typst Packages lists every installed package with its license and sources, and can replace one with a user's modified copy by placing it in the local package directory, which the compiler reads first.

## System Integration

- **Extensions (macOS):** `TypesetQuickLook` previews documents, `TypesetThumbnail` draws the first page as the Finder icon, and `TypesetSpotlight` gives Spotlight the text inside a package.
- **Shortcuts:** `Intents.swift` and `DocumentIntents.swift` offer Compile Typst, Export Typst File as PDF and Create Typst File, plus a Focus filter that turns on distraction-free mode.
- **Printing and sharing:** File > Print and, on macOS, File > Share PDF compile to a temporary PDF first (`DocumentOutput.swift`).
- **Writing Tools:** limited to the prose ranges the language service reports, so markup is never rewritten (`SystemTextSupport.swift`).
- **Settings sync:** `SettingsSync.swift` mirrors a fixed list of preferences through iCloud's key-value store. This needs the `ubiquity-kvstore-identifier` entitlement, so a signed build needs the iCloud capability on its App ID.
- **iCloud Drive folder:** the app declares a public container (`iCloud.com.twarge.app.typeset`, shown as "Typeset" in iCloud Drive) in `NSUbiquitousContainers` and its entitlements. Nothing in the code depends on it; documents can still live anywhere. The folder appears only after a build with a higher `CFBundleVersion` has run.
- **Diagnostics:** MetricKit crash and hang reports are kept as JSON under `Application Support/Typeset/Diagnostics`.
- **Localisation:** user-facing strings are collected in `Resources/Localizable.xcstrings`. Xcode updates it on each build; English is the only language so far.

## Preview Architecture

The preview is the PDF itself, shown with PDFKit. There is no web view and no intermediate HTML.

1. `TypstRenderer.previewPDF(package:)` compiles the package in-process and returns a `PDFPreview`: the PDF data, plus `sourceRects`, one page rectangle for every glyph, shape and image together with the source range that drew it. The rectangles come from the compiler's own laid-out frames (`render_source_rects` in `Vendor/typeset-lang-ffi`).
2. `PDFPreviewView` hosts two `PDFView`s. A new result is loaded into the hidden one, given the visible one's zoom and scroll position, left to render for the warm-up delay, and only then swapped to the front, so the page neither flashes nor jumps while typing.
3. A click in the preview is looked up in the rectangles and becomes a `SourceRange`; `TypesetWorkspaceView` selects that file and range in the editor.
4. ⌘-click in the source goes the other way: `PreviewSourceLocator` finds where that offset was drawn, and the preview scrolls there and marks the spot.
5. Scrolling the two together uses the same rectangles. `PreviewScrollMap` (in `TypesetCore`) groups them into lines of text and keeps the ones that run down the document in the order they were written, which leaves out what is drawn out of order: the outline, running headers, footnotes. A page set in columns is taken as one piece. Between those landmarks the source and the pages move in step, so the map reads both ways, and the line being matched is the middle of each view, moving to the very top and bottom as either end is reached. `PreviewScrollSync` connects the editor's and the preview's scroll views directly, so a tick of the trackpad never passes through SwiftUI state. Each view reports only scrolling the user did or asked for; the one being scrolled leads and the other follows, and after a recompile the preview goes back to where the editor is if the editor led last.

`TypesetCore` still carries the pipeline this replaced: `TypstRenderer.preview(package:)` and `PreviewHTMLBuilder`, which rendered SVG pages into HTML for a WebKit view. Nothing in the app uses it any more; only its tests do.

## Development

Open `Typeset.xcodeproj` and press Run — that is the build system, in its
entirety. Xcode builds its own dependencies: the `TypesetCore` target's first
build phase produces `TypesetLang.xcframework` from the Rust FFI crate. It
checks out the pinned `Vendor/typst` submodule and installs the Apple Rust
targets on first use, so a fresh clone needs no terminal step beyond having
`cargo` installed (rustup's `~/.cargo/bin`, or anywhere on `PATH`).

`make` is the same build from the command line (plain `xcodebuild`, no
overrides):

```sh
make          # macOS app
```

```sh
make ios      # iOS Simulator
```

`make icons` regenerates the checked-in icon artwork; `make screenshots`
remakes the README's screenshots (see [Screenshots](#screenshots)); `make clean`
cleans both platforms. Releases are the App Store workflow
(`.github/workflows/appstore.yml`), which archives and uploads both apps
with the same xcodebuild invocations.

The project contains a unified multiplatform `Typeset` app target, the shared
`TypesetCore` framework with its `TypesetCoreTests`, and three macOS
extensions: `TypesetQuickLook`, `TypesetThumbnail` and `TypesetSpotlight`. The
app sources use platform wrappers for AppKit and UIKit so the same workspace
UI is hosted on macOS, iOS and visionOS.

## Screenshots

The screenshots in [screenshots/](screenshots/), which the README shows, are
made by `Scripts/screenshots.sh`: the documents in
`Scripts/screenshots/documents` on an iPhone and an iPad simulator and on the
Mac, in light and dark. `make screenshots` runs it and installs the results as
AVIF; the script's header lists its options and the shots still made by hand
(the landscape iPad, and the two of a package in Finder). It needs ImageMagick
(`brew install imagemagick`), and the Mac shots need Screen Recording
permission, an unlocked screen, and the screen to themselves for a few seconds
each.

The app takes launch arguments for it, honoured only with `-ScreenshotMode YES`:
see `Sources/TypesetApp/ScreenshotMode.swift`.
`Scripts/screenshots/documents/Typeset.typeset` holds the sample a new document
starts with (`DocumentPackage.defaultFiles()`); copy it across when the sample
changes.

The scripts in `Scripts/screenshots/` are Twarge's shared screenshot kit, the
same in every app: change `kit.sh` in one app and copy it to the others.
