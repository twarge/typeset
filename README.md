# Typeset

<p style="text-align:center;">
  <a href="https://apps.apple.com/us/app/typeset-typst/id6781494180?mt=12">
    <img class="appstore-badge" alt="Download Typeset on the App Store" src="https://twarge.com/img/app-store-badge.svg">
  </a>
</p>

Typeset writes and compiles [Typst](https://typst.app) documents on Mac, iPad and iPhone, with a built-in language server and the whole [universe of packages](https://typst.app/universe/). It is free and open source, and always will be. It needs macOS, iPadOS or iOS 27, or visionOS 27. Typeset is unaffiliated with Typst.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Typeset-macOS-dark.avif">
  <img src="docs/screenshots/Typeset-macOS.avif" alt="Typeset on macOS">
</picture>

Source and a live PDF preview, side by side. Click the preview to jump to the source, scroll the two together, or give the preview its own window. Export, share or print the PDF, or keep an exported copy up to date as you write.

## Language server

Completions as you type, your own `#let` bindings and packages included. Parameters, types and documentation as you call a function. Go to definition, find references, rename, format and Quick Actions.

<div style="display:flex; flex-wrap:wrap; gap:1em; justify-content:center; align-items:flex-start; margin:1.5em 0;">
  <figure style="flex:1 1 16em; max-width:22em; margin:0;">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Typeset-macOS-Suggestion-dark.avif">
      <img src="docs/screenshots/Typeset-macOS-Suggestion.avif" alt="Autocomplete suggestions in Typeset">
    </picture>
    <figcaption style="text-align:center;">Completion</figcaption>
  </figure>
  <figure style="flex:1 1 16em; max-width:22em; margin:0;">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Typeset-macOS-Signature-dark.avif">
      <img src="docs/screenshots/Typeset-macOS-Signature.avif" alt="Function signature hints in Typeset">
    </picture>
    <figcaption style="text-align:center;">Signature help</figcaption>
  </figure>
</div>

## Sidebar

Files, outline, figures, labels with every reference to them, and find and replace across files. Drag files in, out and around, and drop images straight into the source.

<div style="display:flex; flex-wrap:wrap; gap:1em; justify-content:center; align-items:flex-start; margin:1.5em 0;">
  <figure style="flex:1 1 9em; max-width:11em; margin:0;">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Typeset-macOS-Sidebar-Files-dark.avif">
      <img src="docs/screenshots/Typeset-macOS-Sidebar-Files.avif" alt="Files tab in the Typeset sidebar">
    </picture>
    <figcaption style="text-align:center;">Files</figcaption>
  </figure>
  <figure style="flex:1 1 9em; max-width:11em; margin:0;">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Typeset-macOS-Sidebar-Outline-dark.avif">
      <img src="docs/screenshots/Typeset-macOS-Sidebar-Outline.avif" alt="Outline tab in the Typeset sidebar">
    </picture>
    <figcaption style="text-align:center;">Outline</figcaption>
  </figure>
  <figure style="flex:1 1 9em; max-width:11em; margin:0;">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Typeset-macOS-Sidebar-References-dark.avif">
      <img src="docs/screenshots/Typeset-macOS-Sidebar-References.avif" alt="References tab in the Typeset sidebar">
    </picture>
    <figcaption style="text-align:center;">References</figcaption>
  </figure>
</div>

## Log

When a compile fails, the log says what went wrong and where. With Apple Intelligence, Explain rephrases a message in plain words, on the device.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Typeset-macOS-Log-dark.avif">
  <img src="docs/screenshots/Typeset-macOS-Log.avif" alt="The Typeset compile log on macOS">
</picture>

## Layout

Stack source above preview, always or once the window gets tall. Distraction-free mode hides the toolbar until the pointer reaches the top of the window.

<div style="max-width:24em; margin:1.5em auto;">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Typeset-macOS-Tall-dark.avif">
    <img src="docs/screenshots/Typeset-macOS-Tall.avif" alt="Typeset in a tall macOS window with source stacked above the preview">
  </picture>
</div>

## No mystery meat

Typeset opens a `.typ` file anywhere, with its folder, as the `typst` command line would. A `.typeset` document, which iPad and iPhone need, is just a folder: your files, a `.typesetstate` file for the view, and a `.gitignore` that keeps it out of Git. Show Package Contents in Finder opens it.

![The files inside a Typeset package](docs/screenshots/Typeset-Document-Format.avif)

## More

- On the Mac, Quick Look for `.typeset` and `.typ` files, and Finder thumbnails and Spotlight search for packages.
- Shortcuts actions that compile Typst, export a file as PDF and create one, and a Services menu item that compiles selected Typst to PDF.
- Insert ▸ Python Script: a script that runs inside the compiler and feeds the document, with no Python to install, even on iPhone.
- Editing settings that follow you between devices through iCloud.

## iPad

Everything works on iPad, with the sidebar as an inspector.

<div style="max-width:24em; margin:1.5em auto;">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Typeset-iPad-Tall-dark.avif">
    <img src="docs/screenshots/Typeset-iPad-Tall.avif" alt="Typeset on iPad held in portrait orientation">
  </picture>
</div>

## iPhone

On iPhone, write, preview and manage your package's files.

<div style="display:flex; flex-wrap:wrap; gap:1em; justify-content:center; align-items:flex-start; margin:1.5em 0;">
  <figure style="flex:1 1 12em; max-width:15em; margin:0;">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Typeset-iPhone-Code-dark.avif">
      <img src="docs/screenshots/Typeset-iPhone-Code.avif" alt="Editing Typst source on iPhone">
    </picture>
    <figcaption style="text-align:center;">Code</figcaption>
  </figure>
  <figure style="flex:1 1 12em; max-width:15em; margin:0;">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Typeset-iPhone-Preview-dark.avif">
      <img src="docs/screenshots/Typeset-iPhone-Preview.avif" alt="Full-screen document preview on iPhone">
    </picture>
    <figcaption style="text-align:center;">Preview</figcaption>
  </figure>
  <figure style="flex:1 1 12em; max-width:15em; margin:0;">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Typeset-iPhone-Files-dark.avif">
      <img src="docs/screenshots/Typeset-iPhone-Files.avif" alt="Managing package files on iPhone">
    </picture>
    <figcaption style="text-align:center;">Files</figcaption>
  </figure>
</div>

## Support

Report and discuss issues on [GitHub](https://github.com/twarge/typeset/issues). If you're feeling generous, support [Typst](https://typst.app/pricing/) through its web service or [GitHub Sponsors](https://github.com/sponsors/typst).

To build Typeset or work on it, see [docs/development.md](https://github.com/twarge/typeset/blob/main/docs/development.md).
