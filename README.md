# Typeset

<p style="text-align:center;">
  <a href="https://apps.apple.com/us/app/typeset-typst/id6781494180?mt=12">
    <img class="appstore-badge" alt="Download Typeset on the App Store" src="https://twarge.com/img/app-store-badge.svg">
  </a>
</p>

Write and compile [Typst](https://typst.app) documents on Mac, iPad and iPhone. Typeset includes a language server and can import packages from [Typst Universe](https://typst.app/universe/).

Typeset is free and open source, and always will be. It requires macOS 27, iPadOS 27, iOS 27 or visionOS 27. Typeset is unaffiliated with Typst.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Typeset-macOS-dark.avif">
  <img src="docs/screenshots/Typeset-macOS.avif" alt="Typeset on macOS">
</picture>

The live PDF preview sits beside your source. Click anywhere in the PDF to jump to the corresponding code, or ⌘-click the code to see where it appears on the page. The two views scroll together, even if you move the preview to a separate window on Mac.

Export, share or print the PDF. You can also have Typeset update an exported copy as you write.

## Language server

As you type, Typeset suggests completions for your own `#let` bindings and imported packages. When you call a function, you can see its parameters, types and documentation.

Jump to a definition, find references, rename a symbol, format your code or apply Quick Actions.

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

## Draw a symbol

Can't remember a symbol's name? Choose Draw Symbol in the toolbar and sketch it, then pick a match to insert its code. On iPhone, a sketch pad takes the keyboard's place.

On iPad and Mac with Apple Intelligence, you can write out a whole equation: with your finger or Apple Pencil, or with the mouse or trackpad. A model on your device turns it into Typst.

To change an equation you already have, select it, or part of it, and choose Draw Symbol. Typeset writes it out by hand for you to erase and redraw, then replaces the selection. On iPad, double-tap Apple Pencil to switch between the pen and the eraser.

You can also edit the Typst code under the drawing, and the drawing follows. Drag the typeset equation into your document to insert its code, or into another app as a PDF or SVG. The picture carries its Typst code, so you can paste it back into Typeset later and keep editing.

<div style="display:flex; flex-wrap:wrap; gap:1em; justify-content:center; align-items:flex-start; margin:1.5em 0;">
  <figure style="flex:1 1 16em; max-width:22em; margin:0;">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Typeset-macOS-Draw-dark.avif">
      <img src="docs/screenshots/Typeset-macOS-Draw.avif" alt="A sketched triangle on Mac with nabla first in the list of matching symbols">
    </picture>
    <figcaption style="text-align:center;">Mac</figcaption>
  </figure>
  <figure style="flex:1 1 10em; max-width:13em; margin:0;">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Typeset-iPhone-Draw-dark.avif">
      <img src="docs/screenshots/Typeset-iPhone-Draw.avif" alt="The sketch pad in place of the keyboard on iPhone, with matching symbols above it">
    </picture>
    <figcaption style="text-align:center;">iPhone</figcaption>
  </figure>
  <figure style="flex:1 1 14em; max-width:18em; margin:0;">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Typeset-iPad-Draw-dark.avif">
      <img src="docs/screenshots/Typeset-iPad-Draw.avif" alt="A handwritten contour integral on iPad with the typeset equation and its Typst code below">
    </picture>
    <figcaption style="text-align:center;">Equation on iPad</figcaption>
  </figure>
</div>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Typeset-macOS-Equation-dark.avif">
  <img src="docs/screenshots/Typeset-macOS-Equation.avif" alt="The selected formula written out by hand on Mac, its exponent changed from n + 1 to n + 2, ready to replace the original">
</picture>

## Sidebar

Use the sidebar to browse files, jump to headings and figures, or find every reference to a label. You can search and replace across files, drag files into or out of the package, rearrange them and drop images directly into the source.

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

If compilation fails, the log shows the error and its location. With Apple Intelligence, choose Explain for a plain-language explanation generated on your device.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Typeset-macOS-Log-dark.avif">
  <img src="docs/screenshots/Typeset-macOS-Log.avif" alt="The Typeset compile log on macOS">
</picture>

## Layout

You can stack the source above the preview all the time or switch automatically when the window gets tall. In distraction-free mode, move the pointer to the top of the window to reveal the toolbar.

<div style="max-width:24em; margin:1.5em auto;">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Typeset-macOS-Tall-dark.avif">
    <img src="docs/screenshots/Typeset-macOS-Tall.avif" alt="Typeset in a tall macOS window with source stacked above the preview">
  </picture>
</div>

## Files and packages

On Mac, open a `.typ` file wherever it lives. Typeset uses the surrounding folder just as the `typst` command line does.

On iPad and iPhone, use a `.typeset` document. It's a folder containing your files, a `.typesetstate` file that records the view settings and a `.gitignore` that keeps the view settings out of Git. On Mac, choose Show Package Contents in Finder to see the files.

![The files inside a Typeset package](docs/screenshots/Typeset-Document-Format.avif)

## More

- On Mac, use Quick Look to preview `.typeset` and `.typ` files. Finder shows package thumbnails and Spotlight searches the contents.
- In Shortcuts, use Compile Typst, Export Typst File as PDF or Create Typst File. On Mac, choose Compile Typst to PDF from the Services menu to compile selected text.
- Choose Insert ▸ Python Script to generate document content inside the compiler. Python runs even on iPhone, with nothing extra to install.
- Sync editing preferences across devices with iCloud.

## iPad

On iPad, the sidebar opens as an inspector.

<div style="max-width:24em; margin:1.5em auto;">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Typeset-iPad-Tall-dark.avif">
    <img src="docs/screenshots/Typeset-iPad-Tall.avif" alt="Typeset on iPad held in portrait orientation">
  </picture>
</div>

## iPhone

On iPhone, switch between the source, the PDF preview and the files in your package.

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

Report and discuss issues on [GitHub](https://github.com/twarge/typeset/issues). You can support [Typst](https://typst.app/pricing/) through its web service or [GitHub Sponsors](https://github.com/sponsors/typst).

To build Typeset or work on it, see [docs/development.md](https://github.com/twarge/typeset/blob/main/docs/development.md).
