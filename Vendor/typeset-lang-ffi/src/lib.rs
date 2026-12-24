// Copyright (c) 2026 Twarge LLC.
// SPDX-License-Identifier: Apache-2.0

use base64::{Engine as _, engine::general_purpose::STANDARD as BASE64};
use libc::c_char;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::ffi::{CStr, CString};
use std::fmt::Write as _;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use std::sync::atomic::{AtomicBool, Ordering};
use typst::diag::{FileError, FileResult, Severity, SourceDiagnostic};
use typst::foundations::{Bytes, CastInfo, Datetime, Duration, Func, ParamInfo, Repr, Smart, Value};
use typst::layout::{Abs, Frame, FrameItem, Point, Size, Transform};
use typst::syntax::{
    DiagSpan, DiagSpanKind, FileId, LinkedNode, RootedPath, Side, Source, Span, VirtualPath,
    VirtualRoot,
};
use typst::text::{Font, FontBook};
use typst::utils::LazyHash;
use typst::visualize::{CurveItem, Geometry};
use typst::{Feature, Library, LibraryExt, World, WorldExt};
use typst_ide::{
    Completion as IdeCompletion, CompletionKind as IdeCompletionKind,
    Definition as IdeDefinition, IdeWorld, Tooltip as IdeTooltip, autocomplete, definition,
    tooltip,
};
use typst_kit::datetime::Time;
use typst_kit::downloader::{Downloader, SystemDownloader};
use typst_kit::files::{FileLoader, FileStore, FsRoot};
use typst_kit::fonts::{self, FontSource, FontStore};
use typst_kit::packages::{FsPackages, SystemPackages, UniversePackages};
use typst_html::{HtmlDocument, HtmlOptions};
use typst_layout::PagedDocument;
use typst_pdf::{PdfOptions, PdfStandards};
use typst_syntax::{SyntaxKind, SyntaxNode, is_ident, is_valid_label_literal_id, parse};

pub struct TypesetLangSession {
    root: String,
    compile_target: String,
    package_path: String,
    package_cache_path: String,
    files: HashMap<String, String>,
}

static LSP_DEBUG_ENABLED: AtomicBool = AtomicBool::new(false);

#[derive(Serialize)]
struct StatusResponse {
    ok: bool,
    message: Option<String>,
}

#[derive(Serialize)]
struct DiagnosticResponse {
    diagnostics: Vec<Diagnostic>,
}

#[derive(Serialize)]
struct Diagnostic {
    file: String,
    start_utf8: usize,
    end_utf8: usize,
    line: usize,
    column: usize,
    severity: String,
    message: String,
}

#[derive(Serialize)]
struct CompletionResponse {
    completions: Vec<Completion>,
}

#[derive(Serialize)]
struct Completion {
    label: String,
    detail: String,
    insert_text: String,
    insert_text_format: String,
    replace_start_utf8: usize,
    replace_end_utf8: usize,
    filter_text: String,
    sort_text: String,
    documentation: String,
    kind: String,
}

#[derive(Serialize)]
struct HoverResponse {
    hover: Option<Hover>,
}

#[derive(Serialize)]
struct Hover {
    start_utf8: usize,
    end_utf8: usize,
    text: String,
    documentation_url: Option<String>,
}

#[derive(Serialize)]
struct SignatureHelpResponse {
    signature_help: Option<SignatureHelp>,
}

#[derive(Serialize)]
struct SignatureHelp {
    signatures: Vec<SignatureInformation>,
    active_signature: usize,
    active_parameter: usize,
    documentation_url: Option<String>,
    /// UTF-8 offset of the opening parenthesis of the call this describes, so
    /// a client can tell one call from another of the same function. `None`
    /// for a keyword construct, which has no parenthesis of its own.
    call_start: Option<usize>,
}

#[derive(Serialize)]
struct SignatureInformation {
    label: String,
    documentation: String,
    parameters: Vec<ParameterInformation>,
}

#[derive(Serialize)]
struct ParameterInformation {
    label: String,
    documentation: String,
}

#[derive(Serialize)]
struct ProseRangeResponse {
    ranges: Vec<ProseRange>,
}

#[derive(Serialize)]
struct ProseRange {
    start_utf8: usize,
    end_utf8: usize,
}

#[derive(Serialize)]
struct DocumentSymbolsResponse {
    outline: Vec<OutlineItem>,
    figures: Vec<FigureItem>,
    references: Vec<ReferenceGroup>,
}

#[derive(Serialize)]
struct OutlineItem {
    title: String,
    level: usize,
    start_utf8: usize,
    end_utf8: usize,
}

#[derive(Serialize)]
struct FigureItem {
    title: String,
    kind: String,
    label: String,
    start_utf8: usize,
    end_utf8: usize,
}

#[derive(Serialize)]
struct ReferenceGroup {
    name: String,
    has_source: bool,
    source_start_utf8: usize,
    source_end_utf8: usize,
    uses: Vec<SymbolRange>,
}

#[derive(Serialize)]
struct SymbolRange {
    start_utf8: usize,
    end_utf8: usize,
}

#[derive(Clone, Debug, Eq, PartialEq, Hash, Serialize)]
struct SourceLocation {
    path: String,
    start_utf8: usize,
    end_utf8: usize,
}

#[derive(Serialize)]
struct DefinitionResponse {
    location: Option<SourceLocation>,
}

#[derive(Serialize)]
struct ReferencesResponse {
    locations: Vec<SourceLocation>,
}

#[derive(Serialize)]
struct SelectionRangesResponse {
    ranges: Vec<SymbolRange>,
}

#[derive(Serialize)]
struct PrepareRenameResponse {
    preparation: Option<RenamePreparation>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
struct RenamePreparation {
    start_utf8: usize,
    end_utf8: usize,
    placeholder: String,
}

#[derive(Serialize)]
struct RenameResponse {
    edit: Option<WorkspaceTextEdit>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
struct WorkspaceTextEdit {
    files: Vec<FileTextEdits>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
struct FileTextEdits {
    path: String,
    edits: Vec<FormatEdit>,
}

#[derive(Serialize)]
struct FormatResponse {
    edit: Option<FormatEdit>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
struct FormatEdit {
    start_utf8: usize,
    end_utf8: usize,
    text: String,
}

#[derive(Serialize)]
struct CodeActionResponse {
    actions: Vec<CodeAction>,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
struct CodeAction {
    id: String,
    title: String,
    kind: String,
    is_preferred: bool,
    edit: FormatEdit,
}

#[derive(Serialize)]
struct RenderResponse {
    ok: bool,
    message: Option<String>,
    pages: Vec<String>,
    pdf_base64: Option<String>,
    html: Option<String>,
    diagnostics: Vec<Diagnostic>,
    source_rects: Vec<SourceRect>,
}

#[derive(Serialize)]
struct SourceRect {
    page: usize,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    file: String,
    start_utf8: usize,
    end_utf8: usize,
}

fn lsp_debug(message: impl AsRef<str>) {
    if !LSP_DEBUG_ENABLED.load(Ordering::Relaxed) {
        return;
    }
    eprintln!("[Typeset LSP Rust] {}", message.as_ref());
}

fn completion_labels(completions: &[Completion]) -> String {
    completions
        .iter()
        .take(8)
        .map(|completion| completion.label.as_str())
        .collect::<Vec<_>>()
        .join(", ")
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_session_create() -> *mut TypesetLangSession {
    // Null on a panic, which every other entry point already answers with an
    // error response rather than a dereference.
    contain_panic(|| {
        Ok(Box::into_raw(Box::new(TypesetLangSession {
            root: String::new(),
            compile_target: String::new(),
            package_path: String::new(),
            package_cache_path: String::new(),
            files: HashMap::new(),
        })))
    })
    .unwrap_or(std::ptr::null_mut())
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_session_destroy(session: *mut TypesetLangSession) {
    if !session.is_null() {
        let _ = contain_panic(|| {
            unsafe {
                drop(Box::from_raw(session));
            }
            Ok(())
        });
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_set_debug_logging(
    _session: *mut TypesetLangSession,
    enabled: u8,
) -> *mut c_char {
    status_response(|| {
        LSP_DEBUG_ENABLED.store(enabled != 0, Ordering::Relaxed);
        Ok(())
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_set_workspace(
    session: *mut TypesetLangSession,
    root: *const c_char,
    compile_target: *const c_char,
) -> *mut c_char {
    with_session(session, |session| {
        session.root = read_c_string(root)?;
        session.compile_target = read_c_string(compile_target)?;
        lsp_debug(format!(
            "set_workspace root='{}' target='{}'",
            session.root, session.compile_target
        ));
        Ok(status_ok())
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_set_package_storage(
    session: *mut TypesetLangSession,
    package_path: *const c_char,
    package_cache_path: *const c_char,
) -> *mut c_char {
    with_session(session, |session| {
        session.package_path = read_c_string(package_path)?;
        session.package_cache_path = read_c_string(package_cache_path)?;
        lsp_debug(format!(
            "set_package_storage local='{}' exists={} cache='{}' exists={}",
            session.package_path,
            Path::new(&session.package_path).is_dir(),
            session.package_cache_path,
            Path::new(&session.package_cache_path).is_dir()
        ));
        Ok(status_ok())
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_update_file(
    session: *mut TypesetLangSession,
    path: *const c_char,
    text: *const c_char,
) -> *mut c_char {
    with_session(session, |session| {
        session.files.insert(read_c_string(path)?, read_c_string(text)?);
        Ok(status_ok())
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_close_file(
    session: *mut TypesetLangSession,
    path: *const c_char,
) -> *mut c_char {
    with_session(session, |session| {
        session.files.remove(&read_c_string(path)?);
        Ok(status_ok())
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_diagnostics(session: *mut TypesetLangSession) -> *mut c_char {
    with_session(session, |session| {
        let mut diagnostics = Vec::new();
        for (path, text) in &session.files {
            diagnostics.extend(syntax_diagnostics(path, text));
        }
        Ok(to_json(&DiagnosticResponse { diagnostics }))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_completions(
    session: *mut TypesetLangSession,
    path: *const c_char,
    utf8_offset: u32,
) -> *mut c_char {
    with_session(session, |session| {
        let path = read_c_string(path)?;
        let text = session.files.get(&path).cloned().unwrap_or_default();
        let workspace_paths = workspace_file_paths(&session.root)
            .into_iter()
            .filter(|workspace_path| workspace_path != &path)
            .collect::<Vec<_>>();
        lsp_debug(format!(
            "completion request path='{path}' utf8={} text_bytes={} workspace_paths={}",
            utf8_offset,
            text.len(),
            workspace_paths.len()
        ));
        let document = cached_paged_document();
        let completions = completions_for(
            &text,
            utf8_offset as usize,
            &session.root,
            &workspace_paths,
            &session.package_path,
            &session.package_cache_path,
            &session.files,
            &path,
            document.as_deref(),
        );
        lsp_debug(format!(
            "completion response path='{path}' count={} labels=[{}]",
            completions.len(),
            completion_labels(&completions)
        ));
        Ok(to_json(&CompletionResponse { completions }))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_hover(
    session: *mut TypesetLangSession,
    path: *const c_char,
    utf8_offset: u32,
) -> *mut c_char {
    with_session(session, |session| {
        let path = read_c_string(path)?;
        let text = session.files.get(&path).cloned().unwrap_or_default();
        let document = cached_paged_document();
        Ok(to_json(&HoverResponse {
            hover: hover_for(
                &text,
                utf8_offset as usize,
                &session.package_path,
                &session.package_cache_path,
                &session.files,
                &path,
                document.as_deref(),
            ),
        }))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_signature_help(
    session: *mut TypesetLangSession,
    path: *const c_char,
    utf8_offset: u32,
) -> *mut c_char {
    with_session(session, |session| {
        let path = read_c_string(path)?;
        let text = session.files.get(&path).cloned().unwrap_or_default();
        lsp_debug(format!(
            "signature request path='{path}' utf8={} text_bytes={}",
            utf8_offset,
            text.len()
        ));
        let signature_help = signature_help_for(
            &text,
            utf8_offset as usize,
            &session.package_path,
            &session.package_cache_path,
        );
        lsp_debug(format!(
            "signature response path='{path}' label={}",
            signature_help
                .as_ref()
                .and_then(|help| help.signatures.first())
                .map(|signature| signature.label.as_str())
                .unwrap_or("none")
        ));
        Ok(to_json(&SignatureHelpResponse { signature_help }))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_prose_ranges(
    session: *mut TypesetLangSession,
    path: *const c_char,
) -> *mut c_char {
    typeset_lang_prose_ranges_with_options(session, path, 1)
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_prose_ranges_with_options(
    session: *mut TypesetLangSession,
    path: *const c_char,
    ignore_commands: u8,
) -> *mut c_char {
    with_session(session, |session| {
        let path = read_c_string(path)?;
        let text = session.files.get(&path).cloned().unwrap_or_default();
        Ok(to_json(&ProseRangeResponse {
            ranges: prose_ranges_for(&text, ignore_commands != 0),
        }))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_document_symbols(
    session: *mut TypesetLangSession,
    path: *const c_char,
) -> *mut c_char {
    with_session(session, |session| {
        let path = read_c_string(path)?;
        let text = session.files.get(&path).cloned().unwrap_or_default();
        Ok(to_json(&document_symbols_for(&text)))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_definition(
    session: *mut TypesetLangSession,
    path: *const c_char,
    utf8_offset: u32,
) -> *mut c_char {
    with_session(session, |session| {
        let path = read_c_string(path)?;
        Ok(to_json(&DefinitionResponse {
            location: definition_for(&session.files, &path, utf8_offset as usize),
        }))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_references(
    session: *mut TypesetLangSession,
    path: *const c_char,
    utf8_offset: u32,
) -> *mut c_char {
    with_session(session, |session| {
        let path = read_c_string(path)?;
        Ok(to_json(&ReferencesResponse {
            locations: references_for(&session.files, &path, utf8_offset as usize),
        }))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_selection_ranges(
    session: *mut TypesetLangSession,
    path: *const c_char,
    start_utf8: u32,
    end_utf8: u32,
) -> *mut c_char {
    with_session(session, |session| {
        let path = read_c_string(path)?;
        let text = session.files.get(&path).cloned().unwrap_or_default();
        Ok(to_json(&SelectionRangesResponse {
            ranges: selection_ranges_for(
                &text,
                start_utf8 as usize,
                end_utf8 as usize,
            ),
        }))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_prepare_rename(
    session: *mut TypesetLangSession,
    path: *const c_char,
    utf8_offset: u32,
) -> *mut c_char {
    with_session(session, |session| {
        let path = read_c_string(path)?;
        Ok(to_json(&PrepareRenameResponse {
            preparation: rename_target_for(&session.files, &path, utf8_offset as usize)
                .map(|target| target.preparation()),
        }))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_rename(
    session: *mut TypesetLangSession,
    path: *const c_char,
    utf8_offset: u32,
    new_name: *const c_char,
) -> *mut c_char {
    with_session(session, |session| {
        let path = read_c_string(path)?;
        let new_name = read_c_string(new_name)?;
        Ok(to_json(&RenameResponse {
            edit: rename_for(
                &session.files,
                &path,
                utf8_offset as usize,
                &new_name,
            ),
        }))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_format(
    session: *mut TypesetLangSession,
    path: *const c_char,
    start_utf8: u32,
    end_utf8: u32,
    selection_only: u8,
) -> *mut c_char {
    with_session(session, |session| {
        let path = read_c_string(path)?;
        let text = session.files.get(&path).cloned().unwrap_or_default();
        Ok(to_json(&FormatResponse {
            edit: format_for(
                &path,
                &text,
                start_utf8 as usize,
                end_utf8 as usize,
                selection_only != 0,
            ),
        }))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_code_actions(
    session: *mut TypesetLangSession,
    path: *const c_char,
    start_utf8: u32,
    end_utf8: u32,
) -> *mut c_char {
    with_session(session, |session| {
        let path = read_c_string(path)?;
        let text = session.files.get(&path).cloned().unwrap_or_default();
        let actions = code_actions_for(
            &path,
            &text,
            start_utf8 as usize,
            end_utf8 as usize,
        );
        Ok(to_json(&CodeActionResponse { actions }))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_typst_compile_svg(
    root: *const c_char,
    main_path: *const c_char,
    package_path: *const c_char,
    package_cache_path: *const c_char,
    overlay_json: *const c_char,
) -> *mut c_char {
    render_response(|| {
        compile_svg_response(root, main_path, package_path, package_cache_path, overlay_json)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_typst_compile_pdf(
    root: *const c_char,
    main_path: *const c_char,
    package_path: *const c_char,
    package_cache_path: *const c_char,
    overlay_json: *const c_char,
) -> *mut c_char {
    render_response(|| {
        compile_pdf_response(root, main_path, package_path, package_cache_path, overlay_json)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_typst_compile_html(
    root: *const c_char,
    main_path: *const c_char,
    package_path: *const c_char,
    package_cache_path: *const c_char,
    overlay_json: *const c_char,
) -> *mut c_char {
    render_response(|| {
        compile_html_response(root, main_path, package_path, package_cache_path, overlay_json)
    })
}

/// Points the compiler at the directory holding the fonts the app bundles for
/// scripts the system leaves undrawable (see [`bundled_fonts`]).
///
/// Best called before anything asks for fonts, so they are scanned once. It
/// still takes effect afterwards: a store built without this directory (a
/// completion can reach the fonts before the first compile does) is rebuilt on
/// the next request — see [`shared_render_fonts`].
#[unsafe(no_mangle)]
pub extern "C" fn typeset_typst_set_bundled_font_directory(
    directory: *const c_char,
) -> *mut c_char {
    status_response(|| {
        let directory = read_c_string(directory)?;
        *lock(bundled_font_directory()) = Some(PathBuf::from(directory));
        Ok(())
    })
}

/// Builds the shared font store now rather than inside the first compile, so
/// the app can pay for the system font scan in the background at launch
/// instead of in front of the user's first preview. Blocks for the scan the
/// first time; afterwards it returns at once.
#[unsafe(no_mangle)]
pub extern "C" fn typeset_typst_warm_fonts() -> *mut c_char {
    status_response(|| {
        shared_render_fonts();
        Ok(())
    })
}

/// Says what a symbol typed at `utf8_offset` in `text` would be read as:
/// "math", "literal" (a string, raw text or a comment, where only the
/// character itself will do) or "content" (markup and code alike, both of
/// which take an equation). Needs no session: it only parses.
#[unsafe(no_mangle)]
pub extern "C" fn typeset_typst_insertion_context(
    text: *const c_char,
    utf8_offset: u32,
) -> *mut c_char {
    // Not JSON, like the version below: a panic reads as "content".
    into_c_string(
        contain_panic(|| {
            let text = read_c_string(text)?;
            Ok(insertion_context_for(&text, utf8_offset as usize).to_string())
        })
        .unwrap_or_default(),
    )
}

/// Lays out a document, meant to be one equation on a page that fits it, and
/// returns the outlines on its first page as an `EquationLayoutResponse`.
/// Unlike the other compiles it leaves alone the document kept for
/// completions, which this isn't.
#[unsafe(no_mangle)]
pub extern "C" fn typeset_typst_equation_layout(
    root: *const c_char,
    main_path: *const c_char,
    package_path: *const c_char,
    package_cache_path: *const c_char,
    overlay_json: *const c_char,
) -> *mut c_char {
    let response = contain_panic(|| {
        equation_layout_response(root, main_path, package_path, package_cache_path, overlay_json)
    })
    .unwrap_or_else(EquationLayoutResponse::error);
    into_c_string(to_json(&response))
}

/// Finds the expression that a selection inside an equation covers, widened to
/// one that means something by itself. Returns a `MathExpression` as JSON, or
/// "null" for a selection that isn't math. Needs no session: it only parses.
#[unsafe(no_mangle)]
pub extern "C" fn typeset_typst_math_expression(
    text: *const c_char,
    start_utf8: u32,
    end_utf8: u32,
) -> *mut c_char {
    let expression = contain_panic(|| {
        let text = read_c_string(text)?;
        Ok(math_expression_for(&text, start_utf8 as usize, end_utf8 as usize))
    })
    .unwrap_or_default();
    into_c_string(to_json(&expression))
}

/// Returns the version string of the embedded Typst compiler (e.g. "0.15.0").
#[unsafe(no_mangle)]
pub extern "C" fn typeset_typst_version() -> *mut c_char {
    // Not JSON, so a panic leaves nothing to report but an empty string.
    into_c_string(
        contain_panic(|| Ok(typst::utils::version().raw().to_string())).unwrap_or_default(),
    )
}

#[unsafe(no_mangle)]
pub extern "C" fn typeset_lang_string_free(string: *mut c_char) {
    if !string.is_null() {
        let _ = contain_panic(|| {
            unsafe {
                drop(CString::from_raw(string));
            }
            Ok(())
        });
    }
}

/// Runs the body of an entry point, turning a panic into an ordinary error.
///
/// Every `extern "C"` function goes through this. A panic that reaches an
/// `extern "C"` frame aborts the process, so without it one internal error in
/// the compiler, `typst-ide`, or the formatter — all of which see half-typed
/// source on every keystroke — would take the editor and its unsaved text down
/// instead of failing the one request.
///
/// `AssertUnwindSafe` is sound here because nothing a body can leave half
/// done survives the unwind in a harmful state: a session is only ever
/// assigned whole values, the global caches insert only finished entries, and
/// their locks are taken with [`lock`], which shrugs off the poisoning.
fn contain_panic<T>(body: impl FnOnce() -> Result<T, String>) -> Result<T, String> {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(body)) {
        Ok(result) => result,
        Err(payload) => {
            let detail = payload
                .downcast_ref::<&str>()
                .map(|message| message.to_string())
                .or_else(|| payload.downcast_ref::<String>().cloned())
                .unwrap_or_else(|| "unknown panic".to_string());
            Err(format!("Typst hit an internal error: {detail}"))
        }
    }
}

/// Locks a global, ignoring poisoning. A panic is contained at the entry point
/// (see [`contain_panic`]) and the process carries on, so a lock that stayed
/// poisoned would turn one failed request into every later one failing too.
fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// An entry point whose only answer is success or failure.
fn status_response(body: impl FnOnce() -> Result<(), String>) -> *mut c_char {
    into_c_string(match contain_panic(body) {
        Ok(()) => status_ok(),
        Err(message) => to_json(&StatusResponse {
            ok: false,
            message: Some(message),
        }),
    })
}

/// A compile entry point: the response, or the error in the same shape.
fn render_response(body: impl FnOnce() -> Result<RenderResponse, String>) -> *mut c_char {
    into_c_string(match contain_panic(body) {
        Ok(response) => to_json(&response),
        Err(message) => to_json(&RenderResponse::error(message)),
    })
}

fn with_session<F>(session: *mut TypesetLangSession, body: F) -> *mut c_char
where
    F: FnOnce(&mut TypesetLangSession) -> Result<String, String>,
{
    let response = if session.is_null() {
        Err("Language session is null.".to_string())
    } else {
        contain_panic(|| body(unsafe { &mut *session }))
    };

    match response {
        Ok(json) => into_c_string(json),
        Err(message) => into_c_string(to_json(&StatusResponse {
            ok: false,
            message: Some(message),
        })),
    }
}

fn read_c_string(value: *const c_char) -> Result<String, String> {
    if value.is_null() {
        return Err("String argument is null.".to_string());
    }

    unsafe { CStr::from_ptr(value) }
        .to_str()
        .map(|value| value.to_string())
        .map_err(|error| error.to_string())
}

/// One in-memory file for a compile: the package-relative path and its
/// bytes, base64 so binary assets survive the JSON crossing.
#[derive(Deserialize)]
struct OverlayEntry {
    path: String,
    data_base64: String,
}

/// Decodes the compile overlay: a JSON array of `OverlayEntry`, or null for
/// none. Malformed input is an error rather than an empty overlay, since
/// silently compiling stale on-disk sources would misrepresent the editor.
fn parse_overlay(value: *const c_char) -> Result<HashMap<String, Bytes>, String> {
    if value.is_null() {
        return Ok(HashMap::new());
    }
    let json = read_c_string(value)?;
    let entries: Vec<OverlayEntry> = serde_json::from_str(&json)
        .map_err(|error| format!("Compile overlay is malformed: {error}"))?;
    entries
        .into_iter()
        .map(|entry| {
            let bytes = BASE64
                .decode(entry.data_base64)
                .map_err(|error| format!("Compile overlay for {} is malformed: {error}", entry.path))?;
            Ok((entry.path.trim_start_matches('/').to_string(), Bytes::new(bytes)))
        })
        .collect()
}

fn into_c_string(value: String) -> *mut c_char {
    CString::new(value).unwrap_or_default().into_raw()
}

fn status_ok() -> String {
    to_json(&StatusResponse {
        ok: true,
        message: None,
    })
}

fn to_json<T: Serialize>(value: &T) -> String {
    serde_json::to_string(value).unwrap_or_else(|error| {
        format!(
            "{{\"ok\":false,\"message\":\"{}\"}}",
            error.to_string().replace('"', "\\\"")
        )
    })
}

impl RenderResponse {
    fn error(message: String) -> Self {
        Self {
            ok: false,
            message: Some(message),
            pages: Vec::new(),
            pdf_base64: None,
            html: None,
            diagnostics: Vec::new(),
            source_rects: Vec::new(),
        }
    }

    fn compile_error(message: String, diagnostics: Vec<Diagnostic>) -> Self {
        Self {
            ok: false,
            message: Some(message),
            pages: Vec::new(),
            pdf_base64: None,
            html: None,
            diagnostics,
            source_rects: Vec::new(),
        }
    }
}

fn compile_svg_response(
    root: *const c_char,
    main_path: *const c_char,
    package_path: *const c_char,
    package_cache_path: *const c_char,
    overlay_json: *const c_char,
) -> Result<RenderResponse, String> {
    let root = read_c_string(root)?;
    let main_path = read_c_string(main_path)?;
    let package_path = read_c_string(package_path)?;
    let package_cache_path = read_c_string(package_cache_path)?;
    let overlay = parse_overlay(overlay_json)?;
    let (world, document, warnings) =
        match compile_paged_document(&root, &main_path, &package_path, &package_cache_path, overlay) {
            Ok(compilation) => compilation,
            Err(response) => return Ok(response),
        };
    let diagnostics = render_diagnostics(&world, warnings.iter());
    let svg_options = typst_svg::SvgOptions::default();
    let pages = document
        .pages()
        .iter()
        .map(|page| typst_svg::svg(page, &svg_options))
        .collect::<Vec<_>>();
    let source_rects = render_source_rects(&world, &document);
    Ok(RenderResponse {
        ok: true,
        message: None,
        pages,
        pdf_base64: None,
        html: None,
        diagnostics,
        source_rects,
    })
}

fn compile_pdf_response(
    root: *const c_char,
    main_path: *const c_char,
    package_path: *const c_char,
    package_cache_path: *const c_char,
    overlay_json: *const c_char,
) -> Result<RenderResponse, String> {
    let root = read_c_string(root)?;
    let main_path = read_c_string(main_path)?;
    let package_path = read_c_string(package_path)?;
    let package_cache_path = read_c_string(package_cache_path)?;
    let overlay = parse_overlay(overlay_json)?;
    let (world, document, warnings) =
        match compile_paged_document(&root, &main_path, &package_path, &package_cache_path, overlay) {
            Ok(compilation) => compilation,
            Err(response) => return Ok(response),
        };
    let diagnostics = render_diagnostics(&world, warnings.iter());
    let pdf = match typst_pdf::pdf(
        &document,
        &PdfOptions {
            ident: Smart::Auto,
            creator: Smart::Auto,
            timestamp: None,
            page_ranges: None,
            standards: PdfStandards::default(),
            tagged: false,
            pretty: false,
        },
    ) {
        Ok(pdf) => pdf,
        Err(errors) => return Ok(RenderResponse::error(render_error_message(&world, &errors))),
    };

    Ok(RenderResponse {
        ok: true,
        message: None,
        pages: Vec::new(),
        pdf_base64: Some(BASE64.encode(pdf)),
        html: None,
        diagnostics,
        source_rects: render_source_rects(&world, &document),
    })
}

fn compile_html_response(
    root: *const c_char,
    main_path: *const c_char,
    package_path: *const c_char,
    package_cache_path: *const c_char,
    overlay_json: *const c_char,
) -> Result<RenderResponse, String> {
    let root = read_c_string(root)?;
    let main_path = read_c_string(main_path)?;
    let package_path = read_c_string(package_path)?;
    let package_cache_path = read_c_string(package_cache_path)?;
    let overlay = parse_overlay(overlay_json)?;
    let world = RenderWorld::new_for_html(&root, &main_path, &package_path, &package_cache_path, overlay)?;
    let typst::diag::Warned { output, warnings } = typst::compile::<HtmlDocument>(&world);
    comemo::evict(COMEMO_EVICT_MAX_AGE);
    let document = match output {
        Ok(document) => document,
        Err(errors) => {
            let diagnostics = render_diagnostics(&world, errors.iter().chain(warnings.iter()));
            let message = if diagnostics.is_empty() {
                "Typst HTML compilation failed.".to_string()
            } else {
                diagnostics_to_conventional_message(&diagnostics)
            };
            return Ok(RenderResponse::compile_error(message, diagnostics));
        }
    };
    let diagnostics = render_diagnostics(&world, warnings.iter());
    let html = match typst_html::html(&document, &HtmlOptions { pretty: false }) {
        Ok(html) => html,
        Err(errors) => return Ok(RenderResponse::error(render_error_message(&world, &errors))),
    };

    Ok(RenderResponse {
        ok: true,
        message: None,
        pages: Vec::new(),
        pdf_base64: None,
        html: Some(html),
        diagnostics,
        source_rects: Vec::new(),
    })
}

/// The most recent successfully compiled document. Language queries hand it to
/// `typst-ide`, whose tooltips and completions become document-aware: label and
/// bibliography references, evaluated values, and introspection-derived info
/// only exist with a compiled document in hand.
///
/// A single process-global slot, deliberately unkeyed: the render path compiles
/// from a fresh temporary directory every time while the language session
/// roots at the stable workspace mirror, so the two sides share no path to key
/// on. With several documents open, a query from a not-most-recently-compiled
/// document can briefly see the other document's labels until its own next
/// compile (sub-second); `typst-ide` degrades gracefully on a document that
/// doesn't match the source.
static LAST_PAGED_DOCUMENT: Mutex<Option<Arc<PagedDocument>>> = Mutex::new(None);

fn cache_paged_document(document: &PagedDocument) {
    *lock(&LAST_PAGED_DOCUMENT) = Some(Arc::new(document.clone()));
}

fn cached_paged_document() -> Option<Arc<PagedDocument>> {
    lock(&LAST_PAGED_DOCUMENT).clone()
}

fn compile_paged_document(
    root: &str,
    main_path: &str,
    package_path: &str,
    package_cache_path: &str,
    overlay: HashMap<String, Bytes>,
) -> Result<(RenderWorld, PagedDocument, Vec<SourceDiagnostic>), RenderResponse> {
    let compilation = compile_paged_document_uncached(root, main_path, package_path, package_cache_path, overlay)?;
    cache_paged_document(&compilation.1);
    Ok(compilation)
}

fn compile_paged_document_uncached(
    root: &str,
    main_path: &str,
    package_path: &str,
    package_cache_path: &str,
    overlay: HashMap<String, Bytes>,
) -> Result<(RenderWorld, PagedDocument, Vec<SourceDiagnostic>), RenderResponse> {
    let world = RenderWorld::new(root, main_path, package_path, package_cache_path, overlay)
        .map_err(RenderResponse::error)?;
    let typst::diag::Warned { output, warnings } = typst::compile::<PagedDocument>(&world);
    comemo::evict(COMEMO_EVICT_MAX_AGE);
    match output {
        Ok(document) => Ok((world, document, warnings.into_iter().collect())),
        Err(errors) => {
            let diagnostics = render_diagnostics(&world, errors.iter().chain(warnings.iter()));
            let message = if diagnostics.is_empty() {
                "Typst compilation failed.".to_string()
            } else {
                diagnostics_to_conventional_message(&diagnostics)
            };
            Err(RenderResponse::compile_error(message, diagnostics))
        }
    }
}

/// What an equation looks like, for drawing it by hand.
#[derive(Serialize, Default)]
struct EquationLayoutResponse {
    ok: bool,
    message: Option<String>,
    /// The page, in points.
    width: f64,
    height: f64,
    items: Vec<EquationLayoutItem>,
}

/// One character as it was set, with all the pieces a tall brace may be built
/// from, or one line, such as a fraction's.
#[derive(Serialize)]
struct EquationLayoutItem {
    /// Empty for a line.
    text: String,
    /// SVG path data in points from the page's top left. Only M, L, Q, C and Z.
    path: String,
    /// How thick to stroke the path, or 0 to fill it.
    stroke: f64,
}

impl EquationLayoutResponse {
    fn error(message: String) -> Self {
        Self { message: Some(message), ..Default::default() }
    }
}

fn equation_layout_response(
    root: *const c_char,
    main_path: *const c_char,
    package_path: *const c_char,
    package_cache_path: *const c_char,
    overlay_json: *const c_char,
) -> Result<EquationLayoutResponse, String> {
    let (_, document, _) = match compile_paged_document_uncached(
        &read_c_string(root)?,
        &read_c_string(main_path)?,
        &read_c_string(package_path)?,
        &read_c_string(package_cache_path)?,
        parse_overlay(overlay_json)?,
    ) {
        Ok(compilation) => compilation,
        Err(response) => {
            return Err(response.message.unwrap_or_else(|| "Typst compilation failed.".to_string()));
        }
    };
    let page = document.pages().first().ok_or("The equation has no page.")?;
    let mut items = Vec::new();
    collect_equation_items(&page.frame, Transform::identity(), &mut items);
    let size = page.frame.size();
    Ok(EquationLayoutResponse {
        ok: true,
        message: None,
        width: size.x.to_pt(),
        height: size.y.to_pt(),
        items,
    })
}

fn collect_equation_items(frame: &Frame, transform: Transform, items: &mut Vec<EquationLayoutItem>) {
    for (position, item) in frame.items() {
        let transform = transform.pre_concat(Transform::translate(position.x, position.y));
        match item {
            FrameItem::Group(group) => {
                collect_equation_items(&group.frame, transform.pre_concat(group.transform), items);
            }
            FrameItem::Text(text) => {
                let ttf = text.font.ttf();
                let units = text.size.to_pt() / f64::from(ttf.units_per_em());
                let (mut x, mut y) = (0.0, 0.0);
                let mut previous = None;
                for glyph in &text.glyphs {
                    let mut path = EquationPath { transform, units, ..Default::default() };
                    path.x = x + glyph.x_offset.at(text.size).to_pt();
                    path.y = y + glyph.y_offset.at(text.size).to_pt();
                    ttf.outline_glyph(ttf_parser::GlyphId(glyph.id), &mut path);
                    x += glyph.x_advance.at(text.size).to_pt();
                    y += glyph.y_advance.at(text.size).to_pt();
                    if path.data.is_empty() {
                        continue;
                    }
                    // Glyphs for the same characters are pieces of one shape.
                    if previous == Some(glyph.range())
                        && let Some(last) = items.last_mut()
                    {
                        last.path.push_str(&path.data);
                    } else {
                        items.push(EquationLayoutItem {
                            text: text.text.get(glyph.range()).unwrap_or_default().to_string(),
                            path: path.data,
                            stroke: 0.0,
                        });
                    }
                    previous = Some(glyph.range());
                }
            }
            FrameItem::Shape(shape, _) => {
                let mut path = EquationPath { transform, ..Default::default() };
                match &shape.geometry {
                    Geometry::Line(end) => {
                        path.command('M', &[Point::zero()]);
                        path.command('L', &[*end]);
                    }
                    Geometry::Rect(size) => {
                        path.command('M', &[Point::zero()]);
                        path.command('L', &[Point::with_x(size.x)]);
                        path.command('L', &[size.to_point()]);
                        path.command('L', &[Point::with_y(size.y)]);
                        path.command('Z', &[]);
                    }
                    Geometry::Curve(curve) => {
                        for item in &curve.0 {
                            match item {
                                CurveItem::Move(to) => path.command('M', &[*to]),
                                CurveItem::Line(to) => path.command('L', &[*to]),
                                CurveItem::Cubic(a, b, to) => path.command('C', &[*a, *b, *to]),
                                CurveItem::Close => path.command('Z', &[]),
                            }
                        }
                    }
                }
                let stroke = shape.stroke.as_ref().map_or(0.0, |stroke| stroke.thickness.to_pt());
                if stroke > 0.0 || shape.fill.is_some() {
                    items.push(EquationLayoutItem { text: String::new(), path: path.data, stroke });
                }
            }
            FrameItem::Image(..) | FrameItem::Link(..) | FrameItem::Tag(_) => {}
        }
    }
}

/// Writes outlines as SVG path data, in the page's coordinates.
#[derive(Default)]
struct EquationPath {
    data: String,
    transform: Transform,
    /// Where a glyph sits and the size of a font unit. A glyph's y runs up.
    x: f64,
    y: f64,
    units: f64,
}

impl EquationPath {
    fn command(&mut self, letter: char, points: &[Point]) {
        self.data.push(letter);
        for point in points {
            let point = point.transform(self.transform);
            // Writing to a string can't fail.
            let _ = write!(self.data, "{:.2} {:.2} ", point.x.to_pt(), point.y.to_pt());
        }
    }

    fn glyph_point(&self, x: f32, y: f32) -> Point {
        Point::new(
            Abs::pt(self.x + f64::from(x) * self.units),
            Abs::pt(-(self.y + f64::from(y) * self.units)),
        )
    }
}

impl ttf_parser::OutlineBuilder for EquationPath {
    fn move_to(&mut self, x: f32, y: f32) {
        self.command('M', &[self.glyph_point(x, y)]);
    }

    fn line_to(&mut self, x: f32, y: f32) {
        self.command('L', &[self.glyph_point(x, y)]);
    }

    fn quad_to(&mut self, x1: f32, y1: f32, x: f32, y: f32) {
        self.command('Q', &[self.glyph_point(x1, y1), self.glyph_point(x, y)]);
    }

    fn curve_to(&mut self, x1: f32, y1: f32, x2: f32, y2: f32, x: f32, y: f32) {
        self.command('C', &[self.glyph_point(x1, y1), self.glyph_point(x2, y2), self.glyph_point(x, y)]);
    }

    fn close(&mut self) {
        self.command('Z', &[]);
    }
}

fn render_error_message(world: &RenderWorld, errors: &[SourceDiagnostic]) -> String {
    let diagnostics = render_diagnostics(world, errors.iter());
    if diagnostics.is_empty() {
        "Typst export failed.".to_string()
    } else {
        diagnostics_to_conventional_message(&diagnostics)
    }
}

#[derive(Clone, Copy)]
struct SourceRectState {
    transform: Transform,
}

impl SourceRectState {
    fn new() -> Self {
        Self {
            transform: Transform::identity(),
        }
    }

    fn pre_translate(self, pos: Point) -> Self {
        self.pre_concat(Transform::translate(pos.x, pos.y))
    }

    fn pre_concat(self, transform: Transform) -> Self {
        Self {
            transform: self.transform.pre_concat(transform),
        }
    }
}

fn render_source_rects(world: &RenderWorld, document: &PagedDocument) -> Vec<SourceRect> {
    let mut rects = Vec::new();
    for (page_index, page) in document.pages().iter().enumerate() {
        collect_source_rects_in_frame(
            world,
            page_index,
            &page.frame,
            SourceRectState::new(),
            &mut rects,
        );
    }
    rects
}

fn collect_source_rects_in_frame(
    world: &RenderWorld,
    page: usize,
    frame: &Frame,
    state: SourceRectState,
    rects: &mut Vec<SourceRect>,
) {
    for (pos, item) in frame.items() {
        let state = state.pre_translate(*pos);
        match item {
            FrameItem::Group(group) => {
                collect_source_rects_in_frame(
                    world,
                    page,
                    &group.frame,
                    state.pre_concat(group.transform),
                    rects,
                );
            }
            FrameItem::Text(text) => {
                let mut x = Abs::zero();
                let mut y = Abs::zero();
                for glyph in &text.glyphs {
                    let width = glyph.x_advance.at(text.size);
                    let height = text.size;
                    if let Some((file, start_utf8, end_utf8)) = source_range_for_glyph(
                        world,
                        glyph.span.0,
                        glyph.span.1,
                        glyph.range().len(),
                    )
                    {
                        push_source_rect(
                            rects,
                            SourceRectGeometry {
                                page,
                                transform: state.transform,
                                origin: Point::new(x, y - height),
                                size: Size::new(width, height),
                            },
                            file,
                            start_utf8,
                            end_utf8,
                        );
                    }
                    x += width;
                    y += glyph.y_advance.at(text.size);
                }
            }
            FrameItem::Shape(shape, span) => {
                if let Some((file, start_utf8, end_utf8)) = source_range_for_span(world, *span) {
                    let bounds = shape.bbox(true);
                    push_source_rect(
                        rects,
                        SourceRectGeometry {
                            page,
                            transform: state.transform,
                            origin: bounds.min,
                            size: bounds.size(),
                        },
                        file,
                        start_utf8,
                        end_utf8,
                    );
                }
            }
            FrameItem::Image(_, size, span) => {
                if let Some((file, start_utf8, end_utf8)) = source_range_for_span(world, *span) {
                    push_source_rect(
                        rects,
                        SourceRectGeometry {
                            page,
                            transform: state.transform,
                            origin: Point::zero(),
                            size: *size,
                        },
                        file,
                        start_utf8,
                        end_utf8,
                    );
                }
            }
            FrameItem::Link(_, _) | FrameItem::Tag(_) => {}
        }
    }
}

struct SourceRectGeometry {
    page: usize,
    transform: Transform,
    origin: Point,
    size: Size,
}

fn push_source_rect(
    rects: &mut Vec<SourceRect>,
    geometry: SourceRectGeometry,
    file: String,
    start_utf8: usize,
    end_utf8: usize,
) {
    let Some((x, y, width, height)) =
        transformed_bounding_rect(geometry.transform, geometry.origin, geometry.size)
    else {
        return;
    };

    if width <= 0.05 || height <= 0.05 {
        return;
    }

    rects.push(SourceRect {
        page: geometry.page,
        x,
        y,
        width,
        height,
        file,
        start_utf8,
        end_utf8,
    });
}

fn transformed_bounding_rect(
    transform: Transform,
    origin: Point,
    size: Size,
) -> Option<(f64, f64, f64, f64)> {
    let corners = [
        origin,
        Point::new(origin.x + size.x, origin.y),
        Point::new(origin.x, origin.y + size.y),
        Point::new(origin.x + size.x, origin.y + size.y),
    ]
    .map(|point| point.transform(transform));

    let min_x = corners
        .iter()
        .map(|point| point.x.to_pt())
        .fold(f64::INFINITY, f64::min);
    let max_x = corners
        .iter()
        .map(|point| point.x.to_pt())
        .fold(f64::NEG_INFINITY, f64::max);
    let min_y = corners
        .iter()
        .map(|point| point.y.to_pt())
        .fold(f64::INFINITY, f64::min);
    let max_y = corners
        .iter()
        .map(|point| point.y.to_pt())
        .fold(f64::NEG_INFINITY, f64::max);

    if !min_x.is_finite() || !max_x.is_finite() || !min_y.is_finite() || !max_y.is_finite() {
        return None;
    }

    Some((min_x, min_y, max_x - min_x, max_y - min_y))
}

fn source_range_for_glyph(
    world: &RenderWorld,
    span: Span,
    span_offset: u16,
    glyph_len: usize,
) -> Option<(String, usize, usize)> {
    let id = span.id()?;
    let source = world.source(id).ok()?;
    let file = world.name(id);

    if let Some(node) = source.find(span) {
        if matches!(node.kind(), SyntaxKind::Text | SyntaxKind::MathText) {
            let range = node.range();
            let start = (range.start + usize::from(span_offset)).min(range.end);
            let end = (start + glyph_len).min(range.end).max(start);
            return Some((file, start, end));
        }

        let offset = node.offset();
        return Some((file, offset, offset));
    }

    let range = world.range(span)?;
    Some((file, range.start, range.end.max(range.start)))
}

fn source_range_for_span(world: &RenderWorld, span: Span) -> Option<(String, usize, usize)> {
    let id = span.id()?;
    let file = world.name(id);
    let range = world.range(span)?;
    Some((file, range.start, range.end.max(range.start)))
}

fn render_diagnostics<'a>(
    world: &RenderWorld,
    diagnostics: impl IntoIterator<Item = &'a SourceDiagnostic>,
) -> Vec<Diagnostic> {
    diagnostics
        .into_iter()
        .map(|diagnostic| render_diagnostic(world, diagnostic))
        .collect()
}

fn render_diagnostic(world: &RenderWorld, diagnostic: &SourceDiagnostic) -> Diagnostic {
    let id = diagnostic.span.id();
    let file = id
        .map(|id| world.name(id))
        .unwrap_or_else(|| world.main_path.clone());
    let source = id.and_then(|id| world.source(id).ok());
    let range = world.range(diagnostic.span).unwrap_or(0..0);
    let (line, column) = source
        .as_ref()
        .and_then(|source| source.lines().byte_to_line_column(range.start))
        .map(|(line, column)| (line + 1, column + 1))
        .unwrap_or((1, 1));
    Diagnostic {
        file,
        start_utf8: range.start,
        end_utf8: range.end.max(range.start + 1),
        line,
        column,
        severity: match diagnostic.severity {
            Severity::Error => "error",
            Severity::Warning => "warning",
        }
        .to_string(),
        message: diagnostic.message.to_string(),
    }
}

fn diagnostics_to_conventional_message(diagnostics: &[Diagnostic]) -> String {
    diagnostics
        .iter()
        .map(|diagnostic| {
            format!(
                "{}:{}:{}: {}: {}",
                diagnostic.file,
                diagnostic.line,
                diagnostic.column,
                diagnostic.severity,
                diagnostic.message
            )
        })
        .collect::<Vec<_>>()
        .join("\n")
}

struct RenderWorld {
    main_path: String,
    library: &'static LazyHash<Library>,
    fonts: WorldFonts,
    files: FileStore<RenderFiles>,
    now: Time,
}

impl RenderWorld {
    fn new(
        root: &str,
        main_path: &str,
        package_path: &str,
        package_cache_path: &str,
        overlay: HashMap<String, Bytes>,
    ) -> Result<Self, String> {
        Self::new_with_html_feature(root, main_path, package_path, package_cache_path, overlay, false)
    }

    fn new_for_html(
        root: &str,
        main_path: &str,
        package_path: &str,
        package_cache_path: &str,
        overlay: HashMap<String, Bytes>,
    ) -> Result<Self, String> {
        Self::new_with_html_feature(root, main_path, package_path, package_cache_path, overlay, true)
    }

    fn new_with_html_feature(
        root: &str,
        main_path: &str,
        package_path: &str,
        package_cache_path: &str,
        overlay: HashMap<String, Bytes>,
        html_enabled: bool,
    ) -> Result<Self, String> {
        let files = RenderFiles::new(root, main_path, package_path, package_cache_path, overlay)?;
        Ok(Self {
            main_path: main_path.to_string(),
            library: shared_render_library(html_enabled),
            fonts: fonts_for_root(Path::new(root)),
            files: FileStore::new(files),
            now: Time::system(),
        })
    }

    fn name(&self, id: FileId) -> String {
        let vpath = id.vpath();
        match id.root() {
            VirtualRoot::Project => vpath.get_without_slash().into(),
            VirtualRoot::Package(package) => format!("{package}{}", vpath.get_with_slash()),
        }
    }
}

impl World for RenderWorld {
    fn library(&self) -> &LazyHash<Library> {
        self.library
    }

    fn book(&self) -> &LazyHash<FontBook> {
        self.fonts.book()
    }

    fn main(&self) -> FileId {
        self.files.loader().main
    }

    fn source(&self, id: FileId) -> FileResult<Source> {
        self.files.source(id)
    }

    fn file(&self, id: FileId) -> FileResult<Bytes> {
        self.files.file(id)
    }

    fn font(&self, index: usize) -> Option<Font> {
        self.fonts.font(index)
    }

    fn today(&self, offset: Option<Duration>) -> Option<Datetime> {
        self.now.today(offset)
    }
}

/// Serves project files from the document's real folder, except for the
/// paths in `overlay`, whose bytes come from memory. The app passes the
/// files that may differ from disk — the source being edited, anything
/// added or changed in the session — so a compile sees the editor's state
/// without the whole package being mirrored to a temporary directory first.
/// Large assets (images, fonts, data) are read straight from the folder.
struct RenderFiles {
    main: FileId,
    project: FsRoot,
    overlay: HashMap<String, Bytes>,
    packages: SystemPackages,
}

impl RenderFiles {
    fn new(
        root: &str,
        main_path: &str,
        package_path: &str,
        package_cache_path: &str,
        overlay: HashMap<String, Bytes>,
    ) -> Result<Self, String> {
        let root = PathBuf::from(root)
            .canonicalize()
            .map_err(|error| format!("Typst root is unavailable: {error}"))?;
        // An overlaid main file need not exist on disk yet (a source added
        // in the session), so only resolve it through the file system when
        // the file system is where its bytes will come from.
        let virtual_path = if overlay.contains_key(main_path) {
            VirtualPath::new(main_path)
                .map_err(|error| format!("Typst input path is invalid: {error:?}"))?
        } else {
            let input = root
                .join(main_path)
                .canonicalize()
                .map_err(|error| format!("Typst input file is unavailable: {error}"))?;
            VirtualPath::virtualize(&root, &input)
                .map_err(|error| format!("Typst input file must be inside the package: {error:?}"))?
        };
        let main = RootedPath::new(VirtualRoot::Project, virtual_path).intern();
        let packages = SystemPackages::from_parts(
            Some(FsPackages::new(package_path)),
            Some(FsPackages::new(package_cache_path)),
            UniversePackages::new(StallGuardedDownloader::new(SystemDownloader::new("Typeset"))),
        );

        Ok(Self {
            main,
            project: FsRoot::new(root),
            overlay,
            packages,
        })
    }

    fn root(&self, id: FileId) -> FileResult<FsRoot> {
        Ok(match id.root() {
            VirtualRoot::Project => self.project.clone(),
            VirtualRoot::Package(spec) => self.packages.obtain(spec)?,
        })
    }
}

impl FileLoader for RenderFiles {
    fn load(&self, id: FileId) -> FileResult<Bytes> {
        if *id.root() == VirtualRoot::Project
            && let Some(bytes) = self.overlay.get(id.vpath().get_without_slash())
        {
            return Ok(bytes.clone());
        }
        self.root(id)?.load(id.vpath())
    }
}

/// How long a package download may go without delivering anything — response
/// headers first, then each piece of the body — before it is given up on.
const DOWNLOAD_STALL_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(60);

/// Fails a download that stops making progress instead of waiting on it
/// forever.
///
/// `SystemDownloader` bounds only the connect (ureq's 30 s default); once
/// connected it reads with no timeout at all. A connection that stalls mid-body
/// — a captive portal, a cellular handoff — would then block the compile that
/// asked for the package, and with it the one render queue every open document
/// shares, until the app was killed.
///
/// `typst-kit` offers no way to configure its agent, so the transfer runs on a
/// helper thread and this side waits for each piece with a deadline. Giving up
/// abandons that thread rather than stopping it: it ends when the socket does,
/// or at its next piece, when it finds nobody listening. The limit is on
/// silence, not on the whole transfer, so a slow link still finishes.
struct StallGuardedDownloader<D> {
    inner: Arc<D>,
    stall_timeout: std::time::Duration,
}

impl<D: Downloader> StallGuardedDownloader<D> {
    fn new(inner: D) -> Self {
        Self { inner: Arc::new(inner), stall_timeout: DOWNLOAD_STALL_TIMEOUT }
    }
}

/// What the transfer thread sends back: the size hint once the response has
/// arrived, then the body in pieces.
enum DownloadEvent {
    Started(Option<usize>),
    Data(Vec<u8>),
    Finished(std::io::Result<()>),
}

impl<D: Downloader> Downloader for StallGuardedDownloader<D> {
    fn stream(
        &self,
        _key: &dyn std::any::Any,
        url: &str,
    ) -> std::io::Result<(Option<usize>, Box<dyn std::io::Read>)> {
        use std::io::Read;

        // Bounded, so a reader that falls behind slows the transfer down
        // instead of buffering the whole body.
        let (sender, receiver) = std::sync::mpsc::sync_channel(16);
        let inner = self.inner.clone();
        let url = url.to_string();
        std::thread::Builder::new()
            .name("typeset-package-download".to_string())
            .spawn(move || {
                // The caller's key can't cross threads; it only labels progress
                // reporting, which nothing here does.
                let mut reader = match inner.stream(&(), &url) {
                    Ok((hint, reader)) => {
                        if sender.send(DownloadEvent::Started(hint)).is_err() {
                            return;
                        }
                        reader
                    }
                    Err(error) => {
                        let _ = sender.send(DownloadEvent::Finished(Err(error)));
                        return;
                    }
                };
                let mut buffer = vec![0; 64 * 1024];
                loop {
                    let event = match reader.read(&mut buffer) {
                        Ok(0) => DownloadEvent::Finished(Ok(())),
                        Ok(count) => DownloadEvent::Data(buffer[..count].to_vec()),
                        Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
                        Err(error) => DownloadEvent::Finished(Err(error)),
                    };
                    let finished = matches!(event, DownloadEvent::Finished(_));
                    // A closed channel means the other side gave up.
                    if sender.send(event).is_err() || finished {
                        return;
                    }
                }
            })?;

        let mut body = StallGuardedBody {
            receiver,
            stall_timeout: self.stall_timeout,
            pending: Vec::new(),
            position: 0,
            finished: false,
        };
        match body.next_event()? {
            DownloadEvent::Started(hint) => Ok((hint, Box::new(body))),
            DownloadEvent::Finished(Err(error)) => Err(error),
            DownloadEvent::Finished(Ok(())) | DownloadEvent::Data(_) => {
                Err(std::io::Error::other("the download ended before it began"))
            }
        }
    }
}

/// The receiving end of a [`StallGuardedDownloader`] transfer.
struct StallGuardedBody {
    receiver: std::sync::mpsc::Receiver<DownloadEvent>,
    stall_timeout: std::time::Duration,
    pending: Vec<u8>,
    position: usize,
    finished: bool,
}

impl StallGuardedBody {
    fn next_event(&mut self) -> std::io::Result<DownloadEvent> {
        use std::sync::mpsc::RecvTimeoutError;
        self.receiver.recv_timeout(self.stall_timeout).map_err(|error| match error {
            RecvTimeoutError::Timeout => std::io::Error::new(
                std::io::ErrorKind::TimedOut,
                format!(
                    "the download stalled for {} seconds",
                    self.stall_timeout.as_secs()
                ),
            ),
            RecvTimeoutError::Disconnected => {
                std::io::Error::other("the download ended unexpectedly")
            }
        })
    }
}

impl std::io::Read for StallGuardedBody {
    fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
        while self.position == self.pending.len() {
            if self.finished {
                return Ok(0);
            }
            match self.next_event()? {
                DownloadEvent::Data(data) => {
                    self.pending = data;
                    self.position = 0;
                }
                DownloadEvent::Finished(result) => {
                    self.finished = true;
                    result?;
                }
                DownloadEvent::Started(_) => {}
            }
        }
        let count = buffer.len().min(self.pending.len() - self.position);
        buffer[..count].copy_from_slice(&self.pending[self.position..self.position + count]);
        self.position += count;
        Ok(count)
    }
}

/// Where the app keeps its bundled fonts, once Swift has said. Behind a lock
/// rather than a `OnceLock` only because the fonts are found on the Swift side,
/// so a build that can't locate them simply never sets this.
fn bundled_font_directory() -> &'static Mutex<Option<PathBuf>> {
    static DIRECTORY: Mutex<Option<PathBuf>> = Mutex::new(None);
    &DIRECTORY
}

fn discover_fonts(bundled: Option<&Path>) -> FontStore {
    let system: Vec<_> = fonts::system().collect();
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "visionos"))]
    let listed = core_text_fonts::unscanned_faces(&system);

    // macOS's LastResort maps every code point to a placeholder box, and
    // Typst's fallback breaks ties between equally similar fonts by the
    // shortest family name — so "LastResort" outranked real fonts such as
    // "Apple SD Gothic Neo", and Korean rendered as boxes. Without it, a
    // character no font covers is still tofu, just drawn by the text font.
    let mut font_store = FontStore::new();
    font_store.extend(fonts::embedded());
    font_store.extend(
        system
            .into_iter()
            .filter(|(_, info)| !info.is_last_resort()),
    );
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "visionos"))]
    font_store.extend(
        listed
            .into_iter()
            .filter(|(_, info)| !info.is_last_resort()),
    );
    // Last, so that a system font wins any tie against a bundled one.
    font_store.extend(bundled.map(bundled_fonts::faces).unwrap_or_default());
    font_store
}

/// The fonts the app ships itself, for text neither the embedded nor the system
/// fonts can draw. Only Chinese needs this, and only because Apple ships no
/// Chinese font Typst can use: PingFang's outlines are `hvgl`, which nothing but
/// Core Text reads, and the Japanese fonts Chinese text otherwise falls back to
/// (Hiragino Sans on iOS) don't have the simplified-only characters at all — so
/// "汉语" was tofu on iOS however many system fonts we found.
///
/// These do make a document that relies on them render differently outside
/// Typeset, unlike everything else in the book. That's the trade for having it
/// render at all here, and Noto Sans CJK is freely available to whoever opens
/// the document elsewhere.
mod bundled_fonts {
    use super::*;
    use typst::text::{FontFlags, FontInfo};

    /// The families taken from the bundled files, in the order they should rank.
    ///
    /// Chinese only. Japanese and Korean text already reaches a real system font
    /// on both platforms, so Noto's JP and KR faces would only add weight — and
    /// its Chinese faces cover hangul and kana too, which is why they are marked
    /// [supplementary](FontFlags::SUPPLEMENTARY) below. Simplified comes before
    /// traditional because ties go to whichever face was added first, and Typst's
    /// fallback doesn't look at the text's language. The monospaced cuts never
    /// win fallback (Typst reads no monospace flag off them), but a raw block can
    /// ask for them.
    const FAMILIES: [&str; 4] = [
        "Noto Sans CJK SC",
        "Noto Sans CJK TC",
        "Noto Sans Mono CJK SC",
        "Noto Sans Mono CJK TC",
    ];

    /// The faces of [`FAMILIES`] found in `directory`, ranked as that lists
    /// them. Weights come out in whatever order the files are read, which is
    /// fine: Typst picks among a family's faces by weight distance, not order.
    pub(super) fn faces(directory: &Path) -> Vec<(FileFont, FontInfo)> {
        let mut faces: Vec<Vec<(FileFont, FontInfo)>> =
            FAMILIES.iter().map(|_| Vec::new()).collect();
        for path in font_files(directory) {
            // Mapped, not read: the scan below touches only the tables it
            // parses, so the bulk of a 20 MB collection is never paged in.
            let Some(data) = map(&path) else {
                continue;
            };
            let count = ttf_parser::fonts_in_collection(&data).unwrap_or(1);
            for index in 0..count {
                let Some(mut info) = FontInfo::new(&data, index) else {
                    continue;
                };
                if let Some(rank) = FAMILIES.iter().position(|family| *family == info.family) {
                    // Fill gaps in the system's coverage without taking over
                    // text a system font already draws: these faces cover all of
                    // CJK, and their family names are short enough to win
                    // Typst's tie-break against Apple SD Gothic Neo's.
                    info.flags.insert(FontFlags::SUPPLEMENTARY);
                    faces[rank].push((FileFont { path: path.clone(), index, mapped: true }, info));
                }
            }
        }
        faces.into_iter().flatten().collect()
    }

    /// The font files directly inside `directory`, in name order. Not recursive:
    /// this is a directory the app fills, not a document's.
    fn font_files(directory: &Path) -> Vec<PathBuf> {
        let Ok(entries) = fs::read_dir(directory) else {
            return Vec::new();
        };
        let mut files: Vec<PathBuf> = entries
            .flatten()
            .map(|entry| entry.path())
            .filter(|path| {
                path.extension().is_some_and(|extension| {
                    PROJECT_FONT_EXTENSIONS
                        .iter()
                        .any(|known| extension.eq_ignore_ascii_case(known))
                })
            })
            .collect();
        files.sort();
        files
    }
}

/// One face of a font file on disk, loaded only if a document uses it.
///
/// `mapped` files are mapped instead of read. Mapping is what makes carrying
/// large fonts affordable — the CJK and emoji collections run to 20–140 MB, and
/// once a document uses one it stays loaded for the life of the process, as
/// clean reclaimable pages rather than heap that counts against iOS's memory
/// limit. It is only sound while the file cannot change or shrink underneath the
/// mapping, so callers set it for files on a read-only volume and for the app's
/// own bundle, which is sealed by its code signature.
struct FileFont {
    path: PathBuf,
    index: u32,
    mapped: bool,
}

impl FontSource for FileFont {
    fn load(&self) -> Option<Font> {
        let data = if self.mapped {
            map(&self.path)?
        } else {
            Bytes::new(fs::read(&self.path).ok()?)
        };
        Font::new(data, self.index)
    }
}

/// Maps `path` into memory. See [`FileFont`] for when that is sound.
fn map(path: &Path) -> Option<Bytes> {
    let file = fs::File::open(path).ok()?;
    // SAFETY: the caller has established that this file cannot be modified or
    // truncated while the mapping lives.
    Some(Bytes::new(unsafe { memmap2::Mmap::map(&file) }.ok()?))
}

/// The system fonts Core Text lists that `fontdb`'s directory scan never
/// reaches. `fontdb` treats iOS as Linux and finds nothing there at all, and
/// the embedded fonts cover no CJK, Arabic, Indic, or emoji, so all of those
/// rendered as tofu. On macOS `fontdb` already scans the standard font
/// folders, so this adds only what they miss.
#[cfg(any(target_os = "macos", target_os = "ios", target_os = "visionos"))]
mod core_text_fonts {
    use super::*;
    use core_foundation::array::{CFArray, CFArrayRef};
    use core_foundation::base::{CFType, CFTypeRef, TCFType};
    use core_foundation::dictionary::CFDictionaryRef;
    use core_foundation::string::CFStringRef;
    use core_foundation::url::CFURL;
    use std::collections::BTreeSet;
    use typst::text::FontInfo;
    use typst_kit::fonts::FontPath;

    #[link(name = "CoreText", kind = "framework")]
    unsafe extern "C" {
        static kCTFontURLAttribute: CFStringRef;
        fn CTFontCollectionCreateFromAvailableFonts(options: CFDictionaryRef) -> CFTypeRef;
        fn CTFontCollectionCreateMatchingFontDescriptors(collection: CFTypeRef) -> CFArrayRef;
        fn CTFontDescriptorCopyAttribute(
            descriptor: CFTypeRef,
            attribute: CFStringRef,
        ) -> CFTypeRef;
    }

    /// Faces from the files Core Text lists that `scanned` (the `fontdb` scan)
    /// doesn't already cover, in path order so the book stays stable.
    pub(super) fn unscanned_faces(
        scanned: &[(FontPath, FontInfo)],
    ) -> Vec<(FileFont, FontInfo)> {
        let scanned: HashSet<&Path> = scanned
            .iter()
            .map(|(font, _)| font.path.as_path())
            .collect();
        let scanned: HashSet<PathBuf> = scanned
            .into_iter()
            .filter_map(|path| path.canonicalize().ok())
            .collect();

        let mut database = fontdb::Database::new();
        for path in listed_font_files() {
            if path
                .canonicalize()
                .is_ok_and(|canonical| !scanned.contains(&canonical))
            {
                // A file this process can't read is simply skipped.
                let _ = database.load_font_file(&path);
            }
        }

        database
            .faces()
            .filter_map(|face| {
                let fontdb::Source::File(path) = &face.source else {
                    return None;
                };
                // Apple's private faces (`.Geeza Pro Interface`, `.Apple
                // Color Emoji UI`, ...) share files with the public ones, and
                // Core Text hides them from font lists; leave them out too —
                // before `FontInfo::new`, which walks every face's full
                // character map.
                if face.post_script_name.starts_with('.')
                    || face
                        .families
                        .iter()
                        .any(|(family, _)| family.starts_with('.'))
                {
                    return None;
                }
                let info = database.with_face_data(face.id, |data, index| {
                    if drawable(data, index) {
                        FontInfo::new(data, index)
                    } else {
                        None
                    }
                })??;
                let font = FileFont {
                    path: path.clone(),
                    index: face.index,
                    mapped: on_read_only_volume(path),
                };
                Some((font, info))
            })
            .collect()
    }

    /// The files behind every font Core Text lists, except those inside an app
    /// bundle: an app's own fonts (the editor's Fira Code, which iOS registers
    /// from `UIAppFonts`) are listed to that app alone, and must not become
    /// document fonts that render in Typeset and nowhere else. Core Text's
    /// registration scope can't single them out — on iOS every font, system
    /// or bundled, reports the same one.
    pub(super) fn listed_font_files() -> BTreeSet<PathBuf> {
        let mut files = BTreeSet::new();
        // SAFETY: plain Core Text calls; every returned object follows the
        // create rule and is released by its wrapper.
        unsafe {
            let collection = CTFontCollectionCreateFromAvailableFonts(std::ptr::null());
            if collection.is_null() {
                return files;
            }
            let collection = CFType::wrap_under_create_rule(collection);
            let descriptors =
                CTFontCollectionCreateMatchingFontDescriptors(collection.as_CFTypeRef());
            if descriptors.is_null() {
                return files;
            }
            let descriptors = CFArray::<CFType>::wrap_under_create_rule(descriptors);
            for descriptor in descriptors.iter() {
                if let Some(path) = copy_attribute(&descriptor, kCTFontURLAttribute)
                    .and_then(|url| url.downcast_into::<CFURL>())
                    .and_then(|url| url.to_path())
                    && !inside_app_bundle(&path)
                {
                    files.insert(path);
                }
            }
        }
        files
    }

    /// Whether Typst can draw the face's glyphs, which takes TrueType or CFF
    /// outlines, or color bitmaps or SVG glyphs. PingFang, as shipped with
    /// iOS 26 and macOS 27, carries only `hvgl` outlines, a format nothing but
    /// Core Text reads: its character map covers every CJK character, so
    /// fallback would pick it and then draw nothing at all.
    fn drawable(data: &[u8], index: u32) -> bool {
        let Ok(face) = ttf_parser::RawFace::parse(data, index) else {
            return false;
        };
        [b"glyf", b"CFF ", b"CFF2", b"sbix", b"CBDT", b"SVG "]
            .iter()
            .any(|tag| face.table(ttf_parser::Tag::from_bytes(tag)).is_some())
    }

    fn inside_app_bundle(path: &Path) -> bool {
        path.ancestors().skip(1).any(|ancestor| {
            ancestor
                .extension()
                .is_some_and(|extension| extension == "app" || extension == "appex")
        })
    }

    fn copy_attribute(descriptor: &CFType, attribute: CFStringRef) -> Option<CFType> {
        // SAFETY: `descriptor` is a live font descriptor, and the copied value
        // (if any) is owned by the returned wrapper.
        unsafe {
            let value = CTFontDescriptorCopyAttribute(descriptor.as_CFTypeRef(), attribute);
            (!value.is_null()).then(|| CFType::wrap_under_create_rule(value))
        }
    }

    /// Whether `path` sits on a volume mounted read-only — the sealed system
    /// volume, on both platforms — so a mapping of it can never see the file
    /// change or shrink (see [`FileFont`]).
    fn on_read_only_volume(path: &Path) -> bool {
        use std::os::unix::ffi::OsStrExt;

        let Ok(path) = CString::new(path.as_os_str().as_bytes()) else {
            return false;
        };
        let mut stats = std::mem::MaybeUninit::<libc::statfs>::uninit();
        // SAFETY: `path` is NUL-terminated, and `stats` is read only after
        // `statfs` succeeded and filled it in.
        unsafe {
            libc::statfs(path.as_ptr(), stats.as_mut_ptr()) == 0
                && (stats.assume_init().f_flags & libc::MNT_RDONLY as u32) != 0
        }
    }

}

/// Bound the incremental compilation cache so it doesn't grow without limit
/// across edits, while keeping entries reused by recent compiles. Evicted once
/// per compile, like `typst watch`.
const COMEMO_EVICT_MAX_AGE: usize = 30;

/// The render font store, scanned once and shared by every compile. Rendering
/// needs real fonts (unlike the completion path's empty book), but the expensive
/// system font scan happens only on the first request — every subsequent
/// `RenderWorld` reuses it, like `typst watch` rather than `typst compile`.
///
/// "Once" has one exception. The bundled font directory arrives from Swift, and
/// a completion can ask for fonts before Swift has said where it is; a store
/// latched for good at that moment would leave Chinese as tofu until relaunch.
/// So the store remembers which directory it was built with, and a request
/// that finds a different one set rebuilds it. That costs a second scan, in
/// the one case where the first was wrong.
fn shared_render_fonts() -> &'static FontStore {
    shared_render_fonts_and_len().0
}

/// The shared store with the number of faces in its book ([`FontBook`] exposes
/// no length, so it is counted once per store). Taken together because the two
/// must describe the same store, which a rebuild in between would break.
fn shared_render_fonts_and_len() -> (&'static FontStore, usize) {
    struct SharedFonts {
        store: &'static FontStore,
        len: usize,
        bundled: Option<PathBuf>,
    }
    static SHARED: Mutex<Option<SharedFonts>> = Mutex::new(None);

    // Held across the scan, so requests racing for the first store (a compile
    // and a completion) share one scan instead of each doing their own.
    let mut shared = lock(&SHARED);
    let bundled = lock(bundled_font_directory()).clone();
    if let Some(current) = shared.as_ref().filter(|current| current.bundled == bundled) {
        return (current.store, current.len);
    }
    // Leaked rather than dropped: merged stores and live worlds hold the old
    // one by `'static` reference. A rebuild happens at most once per change of
    // directory, which the app makes once.
    let store: &'static FontStore = Box::leak(Box::new(discover_fonts(bundled.as_deref())));
    let book = store.book();
    let len = (0usize..).find(|&index| book.info(index).is_none()).unwrap_or(0);
    *shared = Some(SharedFonts { store, len, bundled });
    (store, len)
}

/// The fonts visible to one compile or completion request: the shared
/// embedded/system store, plus any font files found in the project root.
/// Project fonts are appended after the shared store's entries, matching the
/// order `typst compile --font-path <root>` produces.
enum WorldFonts {
    /// The project holds no font files; the shared store, untouched.
    Shared(&'static FontStore),
    /// The shared store with the project's faces appended.
    Merged(Arc<MergedFonts>),
    /// No fonts at all, for worlds that must never touch the filesystem.
    Empty,
}

struct MergedFonts {
    base: &'static FontStore,
    base_len: usize,
    /// Loaded project faces, in book order after the shared store's entries.
    faces: Vec<Font>,
    book: LazyHash<FontBook>,
}

impl WorldFonts {
    fn book(&self) -> &LazyHash<FontBook> {
        match self {
            WorldFonts::Shared(store) => store.book(),
            WorldFonts::Merged(merged) => &merged.book,
            WorldFonts::Empty => shared_empty_font_book(),
        }
    }

    fn font(&self, index: usize) -> Option<Font> {
        match self {
            WorldFonts::Shared(store) => store.font(index),
            WorldFonts::Merged(merged) => match index.checked_sub(merged.base_len) {
                None => merged.base.font(index),
                Some(project_index) => merged.faces.get(project_index).cloned(),
            },
            WorldFonts::Empty => None,
        }
    }
}

/// Font file extensions picked up from a project root (the set `fontdb`
/// recognizes; Typst cannot load WOFF).
const PROJECT_FONT_EXTENSIONS: [&str; 4] = ["ttf", "otf", "ttc", "otc"];

/// One font file discovered in a project root.
struct ProjectFontFile {
    path: PathBuf,
    len: u64,
    modified: Option<std::time::SystemTime>,
}

/// All font files under `root`, sorted by path so the font book's order (and
/// therefore its hash, which the incremental compilation cache keys on) is
/// stable across compiles regardless of directory iteration order.
fn project_font_files(root: &Path) -> Vec<ProjectFontFile> {
    let mut files = Vec::new();
    collect_project_font_files(root, &mut files);
    files.sort_by(|a, b| a.path.cmp(&b.path));
    files
}

fn collect_project_font_files(directory: &Path, files: &mut Vec<ProjectFontFile>) {
    let Ok(entries) = fs::read_dir(directory) else {
        return;
    };
    for entry in entries.flatten() {
        if entry.file_name().to_string_lossy().starts_with('.') {
            continue;
        }
        let path = entry.path();
        if path.is_dir() {
            collect_project_font_files(&path, files);
        } else if path.extension().is_some_and(|extension| {
            PROJECT_FONT_EXTENSIONS
                .iter()
                .any(|known| extension.eq_ignore_ascii_case(known))
        }) {
            let Ok(metadata) = entry.metadata() else {
                continue;
            };
            files.push(ProjectFontFile {
                path,
                len: metadata.len(),
                modified: metadata.modified().ok(),
            });
        }
    }
}

/// Content key for one font file: its length plus a hash of the head and tail.
/// Probing 128KB bounds the per-compile cost for large fonts; any realistic
/// font edit changes the length or the table directory at the head.
fn font_content_key(file: &ProjectFontFile) -> Option<u64> {
    use std::collections::hash_map::DefaultHasher;
    use std::hash::{Hash, Hasher};
    use std::io::{Read, Seek, SeekFrom};

    const PROBE: u64 = 64 * 1024;
    let mut handle = fs::File::open(&file.path).ok()?;
    let mut hasher = DefaultHasher::new();
    file.len.hash(&mut hasher);
    let mut head = vec![0u8; PROBE.min(file.len) as usize];
    handle.read_exact(&mut head).ok()?;
    head.hash(&mut hasher);
    if file.len > PROBE {
        let mut tail = vec![0u8; PROBE as usize];
        handle.seek(SeekFrom::Start(file.len - PROBE)).ok()?;
        handle.read_exact(&mut tail).ok()?;
        tail.hash(&mut hasher);
    }
    Some(hasher.finish())
}

/// Parsed faces per font-file content key. Every compile materializes the
/// package into a fresh directory, so caching must key on content, not path;
/// an unchanged font is read and parsed in full only once.
fn cached_project_faces(key: u64, path: &Path) -> Arc<Vec<Font>> {
    static CACHE: OnceLock<Mutex<HashMap<u64, Arc<Vec<Font>>>>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    if let Some(faces) = lock(cache).get(&key) {
        return faces.clone();
    }
    let faces: Arc<Vec<Font>> = Arc::new(
        fs::read(path)
            .ok()
            .map(|data| Font::iter(Bytes::new(data)).collect())
            .unwrap_or_default(),
    );
    let mut cache = lock(cache);
    if cache.len() >= 64 {
        cache.clear();
    }
    cache.insert(key, faces.clone());
    faces
}

type RootFingerprint = Vec<(PathBuf, u64, Option<std::time::SystemTime>)>;

/// Resolves the fonts for a compile or completion rooted at `root`: the shared
/// store when the project holds no fonts, otherwise a merged store with the
/// project's faces appended. Two cache layers keep repeated requests cheap:
/// a per-root fingerprint (paths, sizes, mtimes) that skips all font reads for
/// an unchanged root — the completion path hits this on every keystroke — and
/// a content-keyed merged-store cache that keeps the same `Arc` (and therefore
/// the same lazily-computed book hash, preserving the incremental compilation
/// cache) across the fresh temp directories each compile materializes.
fn fonts_for_root(root: &Path) -> WorldFonts {
    use std::collections::hash_map::DefaultHasher;
    use std::hash::{Hash, Hasher};

    // Resolved once, so everything below agrees on which store is the base
    // even if it is rebuilt meanwhile (see `shared_render_fonts`).
    let (base, base_len) = shared_render_fonts_and_len();
    let files = project_font_files(root);
    if files.is_empty() {
        return WorldFonts::Shared(base);
    }

    static ROOT_CACHE: OnceLock<Mutex<Vec<(PathBuf, RootFingerprint, Arc<MergedFonts>)>>> =
        OnceLock::new();
    let root_cache = ROOT_CACHE.get_or_init(|| Mutex::new(Vec::new()));

    let fingerprint: RootFingerprint = files
        .iter()
        .map(|file| (file.path.clone(), file.len, file.modified))
        .collect();
    {
        let mut cache = lock(root_cache);
        if let Some(position) = cache.iter().position(|(cached_root, cached_fingerprint, _)| {
            cached_root == root && *cached_fingerprint == fingerprint
        })
            // A merged store over a base that has since been rebuilt (see
            // `shared_render_fonts`) is stale; fall through and merge again.
            && std::ptr::eq(cache[position].2.base, base)
        {
            let entry = cache.remove(position);
            let merged = entry.2.clone();
            cache.push(entry);
            return WorldFonts::Merged(merged);
        }
    }

    let mut keyed = Vec::new();
    for file in &files {
        if let Some(key) = font_content_key(file) {
            keyed.push((key, file));
        }
    }
    if keyed.is_empty() {
        return WorldFonts::Shared(base);
    }
    let mut combined_hasher = DefaultHasher::new();
    for (key, _) in &keyed {
        key.hash(&mut combined_hasher);
    }
    // Keyed on the base store too, so a rebuilt base never reuses a merge made
    // over the one it replaced.
    std::ptr::from_ref(base).hash(&mut combined_hasher);
    let combined = combined_hasher.finish();

    static MERGED_CACHE: OnceLock<Mutex<HashMap<u64, Arc<MergedFonts>>>> = OnceLock::new();
    let merged_cache = MERGED_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    // The lock is held across the build so concurrent requests for the same
    // content (a compile racing a completion) share one `Arc` — and therefore
    // one lazily-computed book hash, which the incremental cache keys on —
    // instead of each reading and parsing every font themselves.
    let merged = {
        let mut cache = lock(merged_cache);
        if let Some(existing) = cache.get(&combined) {
            existing.clone()
        } else {
            if cache.len() >= 8 {
                cache.clear();
            }
            let mut faces = Vec::new();
            for (key, file) in &keyed {
                faces.extend(cached_project_faces(*key, &file.path).iter().cloned());
            }
            let mut book = FontBook::clone(base.book());
            for font in &faces {
                book.push(font.info().clone());
            }
            let merged = Arc::new(MergedFonts {
                base,
                base_len,
                faces,
                book: LazyHash::new(book),
            });
            cache.insert(combined, merged.clone());
            merged
        }
    };

    {
        let mut cache = lock(root_cache);
        cache.retain(|(cached_root, _, _)| cached_root != root);
        cache.push((root.to_path_buf(), fingerprint, merged.clone()));
        if cache.len() > 16 {
            cache.remove(0);
        }
    }

    WorldFonts::Merged(merged)
}

/// The render library, built once per feature set and shared, so a fresh
/// `RenderWorld` per compile never rebuilds the standard library. The non-HTML
/// library is the same instance the completion path already shares.
fn shared_render_library(html_enabled: bool) -> &'static LazyHash<Library> {
    if !html_enabled {
        return shared_completion_library();
    }
    static HTML_LIBRARY: OnceLock<LazyHash<Library>> = OnceLock::new();
    HTML_LIBRARY.get_or_init(|| {
        LazyHash::new(
            Library::builder()
                .with_features([Feature::Html].into_iter().collect())
                .build(),
        )
    })
}

fn syntax_diagnostics(path: &str, text: &str) -> Vec<Diagnostic> {
    let source = Source::detached(text);
    let (errors, _warnings) = source.root().errors_and_warnings();
    errors
        .into_iter()
        .map(|error| {
            let range = diag_span_range(&source, error.span).unwrap_or(0..0);
            let (line, column) = line_column_for_utf8_offset(text, range.start);
            Diagnostic {
                file: path.to_string(),
                start_utf8: range.start,
                end_utf8: range.end.max(range.start + 1),
                line,
                column,
                severity: "error".to_string(),
                message: error.message.to_string(),
            }
        })
        .collect()
}

/// Resolve a diagnostic span to a byte range within a single source (used when
/// there is no `World` available, e.g. for standalone syntax diagnostics).
fn diag_span_range(source: &Source, span: DiagSpan) -> Option<std::ops::Range<usize>> {
    match span.get() {
        DiagSpanKind::Detached => None,
        DiagSpanKind::Number { num, sub_range, .. } => source.range(num, sub_range),
        DiagSpanKind::Range { range, .. } => Some(range),
    }
}

fn line_column_for_utf8_offset(text: &str, offset: usize) -> (usize, usize) {
    let clamped = clamp_to_char_boundary(text, offset);
    let prefix = text.get(..clamped).unwrap_or("");
    let line = prefix.bytes().filter(|byte| *byte == b'\n').count() + 1;
    let line_start = prefix.rfind('\n').map(|index| index + 1).unwrap_or(0);
    let column = prefix[line_start..].chars().count() + 1;
    (line, column)
}

fn completions_for(
    text: &str,
    utf8_offset: usize,
    root: &str,
    workspace_paths: &[String],
    package_path: &str,
    package_cache_path: &str,
    session_files: &HashMap<String, String>,
    main_path: &str,
    document: Option<&PagedDocument>,
) -> Vec<Completion> {
    let offset = clamp_to_char_boundary(text, utf8_offset);
    if let Some(path_context) = path_completion_context(text, offset) {
        let typed = text
            .get(path_context.replace_start_utf8..path_context.replace_end_utf8)
            .unwrap_or("");
        lsp_debug(format!(
            "completion branch=path kind={:?} typed='{typed}'",
            path_context.kind
        ));
        return path_completions(workspace_paths, text, path_context, package_path, package_cache_path);
    }

    let replacement = completion_replacement_range(text, offset);
    if let Some(import_context) = package_import_list_completion_context(text, offset) {
        lsp_debug(format!(
            "completion branch=package-import-list spec={} replace={}..{}",
            import_context.spec.label(),
            import_context.replace_start_utf8,
            import_context.replace_end_utf8
        ));
        return package_import_item_completions(
            import_context,
            package_path,
            package_cache_path,
        );
    }

    // After `@` only actual references belong — labels and bibliography keys,
    // the same list the references sidebar shows, sourced from `typst-ide` and
    // the compiled document. Suppress everything else (especially the package
    // export supplement below, which would flood the reference popup).
    let reference_context = replacement
        .start
        .checked_sub(1)
        .and_then(|index| text.as_bytes().get(index))
        == Some(&b'@');
    if reference_context {
        let completions: Vec<Completion> =
            autocomplete_completions(session_files, root, main_path, text, offset, document)
                .into_iter()
                .filter(|completion| completion.kind == "reference")
                .collect();
        lsp_debug(format!("completion branch=reference items={}", completions.len()));
        return completions;
    }

    // Everything else is delegated to typst's real autocompletion engine
    // (`typst-ide`), which is fully context-aware: standard-library functions,
    // locally-bound `#let` variables, function parameters, field accesses
    // (`obj.field`), set/show rules, language keywords, and `@label` references
    // all originate here. Installed-package export symbols are supplemented
    // separately, because the lightweight completion world does not load
    // packages from disk.
    let mut completions =
        autocomplete_completions(session_files, root, main_path, text, offset, document);

    let package_completions = package_symbol_completions(
        text,
        replacement.clone(),
        package_path,
        package_cache_path,
    );
    lsp_debug(format!(
        "completion branch=autocomplete items={} package_symbols={}",
        completions.len(),
        package_completions.len()
    ));
    completions.extend(package_completions);
    completions
}

/// A minimal [`World`] / [`IdeWorld`] used solely to drive `typst-ide`'s
/// autocompletion. It serves the session's in-memory editor buffers as sources
/// (so completions reflect unsaved edits and cross-file `#let` bindings) and
/// the full standard library. It is built with [`WorldFonts::Empty`] — cheap on
/// every keystroke — and only the completion request itself upgrades `fonts`
/// to the real book, so `#set text(font: ...)` completes the same families a
/// compile can actually resolve (shared store plus project fonts).
struct CompletionWorld {
    main: FileId,
    sources: HashMap<FileId, Source>,
    fonts: WorldFonts,
    now: Time,
}

impl World for CompletionWorld {
    fn library(&self) -> &LazyHash<Library> {
        shared_completion_library()
    }

    fn book(&self) -> &LazyHash<FontBook> {
        self.fonts.book()
    }

    fn main(&self) -> FileId {
        self.main
    }

    fn source(&self, id: FileId) -> FileResult<Source> {
        self.sources
            .get(&id)
            .cloned()
            .ok_or_else(|| FileError::NotFound(PathBuf::from(id.vpath().get_with_slash())))
    }

    fn file(&self, id: FileId) -> FileResult<Bytes> {
        Err(FileError::NotFound(
            PathBuf::from(id.vpath().get_with_slash()),
        ))
    }

    fn font(&self, index: usize) -> Option<Font> {
        self.fonts.font(index)
    }

    fn today(&self, offset: Option<Duration>) -> Option<Datetime> {
        self.now.today(offset)
    }
}

impl IdeWorld for CompletionWorld {
    fn upcast(&self) -> &dyn World {
        self
    }

    fn files(&self) -> Vec<FileId> {
        self.sources.keys().copied().collect()
    }
}

/// The standard library, built once and shared. `World: Send + Sync` guarantees
/// `LazyHash<Library>` is `Sync`, so a single instance can back every completion
/// request rather than rebuilding the library on each keystroke.
fn shared_completion_library() -> &'static LazyHash<Library> {
    static LIBRARY: OnceLock<LazyHash<Library>> = OnceLock::new();
    LIBRARY.get_or_init(|| LazyHash::new(Library::builder().build()))
}

/// An empty font book, shared. Backs [`WorldFonts::Empty`], the default for
/// IDE queries (hover, definition, rename) that never consult fonts; the
/// completion request swaps in the real book via [`fonts_for_root`].
fn shared_empty_font_book() -> &'static LazyHash<FontBook> {
    static BOOK: OnceLock<LazyHash<FontBook>> = OnceLock::new();
    BOOK.get_or_init(|| LazyHash::new(FontBook::new()))
}

/// Builds the [`FileId`] for a project-relative path (the form stored in the
/// session's file map).
fn project_file_id(path: &str) -> Option<FileId> {
    let vpath = VirtualPath::new(path).ok()?;
    Some(RootedPath::new(VirtualRoot::Project, vpath).intern())
}

/// Assembles a [`CompletionWorld`] from the session's in-memory files, ensuring
/// the file being edited reflects the exact current buffer (`main_text`).
fn build_completion_world(
    session_files: &HashMap<String, String>,
    main_path: &str,
    main_text: &str,
) -> Option<CompletionWorld> {
    let main = project_file_id(main_path)?;
    let mut sources = HashMap::new();
    for (path, content) in session_files {
        if let Some(id) = project_file_id(path) {
            sources.insert(id, Source::new(id, content.clone()));
        }
    }
    sources.insert(main, Source::new(main, main_text.to_string()));
    Some(CompletionWorld {
        main,
        sources,
        fonts: WorldFonts::Empty,
        now: Time::system(),
    })
}

fn project_source_location(
    _world: &CompletionWorld,
    id: FileId,
    range: std::ops::Range<usize>,
) -> SourceLocation {
    SourceLocation {
        path: id.vpath().get_without_slash().into(),
        start_utf8: range.start,
        end_utf8: range.end.max(range.start),
    }
}

fn ide_definition_location(
    world: &CompletionWorld,
    definition: IdeDefinition,
) -> Option<SourceLocation> {
    match definition {
        IdeDefinition::Span(span) => {
            let id = span.id()?;
            let range = world.range(span)?;
            Some(project_source_location(world, id, range))
        }
        IdeDefinition::File(id) => Some(project_source_location(world, id, 0..0)),
        IdeDefinition::Std(_) => None,
    }
}

fn semantic_definition_at(
    world: &CompletionWorld,
    source: &Source,
    offset: usize,
) -> Option<SourceLocation> {
    semantic_ide_definition_at(world, source, offset)
        .and_then(|definition| ide_definition_location(world, definition))
}

fn semantic_ide_definition_at(
    world: &CompletionWorld,
    source: &Source,
    offset: usize,
) -> Option<IdeDefinition> {
    let offset = offset.min(source.text().len());
    definition(
        world,
        None::<&PagedDocument>,
        source,
        offset,
        Side::After,
    )
    .or_else(|| {
        definition(
            world,
            None::<&PagedDocument>,
            source,
            offset,
            Side::Before,
        )
    })
}

fn collect_syntax_ranges(
    node: &SyntaxNode,
    offset: usize,
    kind: SyntaxKind,
    ranges: &mut Vec<std::ops::Range<usize>>,
) {
    let end = offset + node.len();
    if node.kind() == kind {
        ranges.push(offset..end);
    }
    let mut child_offset = offset;
    for child in node.children() {
        collect_syntax_ranges(child, child_offset, kind, ranges);
        child_offset += child.len();
    }
}

fn syntax_range_at(source: &Source, offset: usize, kind: SyntaxKind) -> Option<std::ops::Range<usize>> {
    let mut ranges = Vec::new();
    collect_syntax_ranges(source.root(), 0, kind, &mut ranges);
    ranges
        .into_iter()
        .filter(|range| range.start <= offset && offset <= range.end)
        .min_by_key(|range| range.end.saturating_sub(range.start))
}

fn selection_ranges_for(text: &str, start: usize, end: usize) -> Vec<SymbolRange> {
    if text.is_empty() {
        return Vec::new();
    }
    let mut start = clamp_to_char_boundary(text, start);
    let mut end = clamp_to_char_boundary(text, end);
    if end < start {
        std::mem::swap(&mut start, &mut end);
    }

    let source = Source::detached(text);
    let mut ranges = Vec::new();
    collect_enclosing_selection_ranges(source.root(), 0, start, end, text.len(), &mut ranges);
    ranges.sort_by_key(|range| (
        range.end_utf8.saturating_sub(range.start_utf8),
        std::cmp::Reverse(range.start_utf8),
    ));
    ranges.dedup_by_key(|range| (range.start_utf8, range.end_utf8));
    ranges
}

fn collect_enclosing_selection_ranges(
    node: &SyntaxNode,
    offset: usize,
    selection_start: usize,
    selection_end: usize,
    text_length: usize,
    ranges: &mut Vec<SymbolRange>,
) {
    let node_end = offset + node.len();
    let contains_selection = if selection_start == selection_end {
        let probe = if selection_start == 0 {
            0
        } else {
            selection_start.min(text_length).saturating_sub(1)
        };
        offset <= probe && probe < node_end
    } else {
        offset <= selection_start && selection_end <= node_end
    };
    if !contains_selection {
        return;
    }
    if node_end > offset {
        ranges.push(SymbolRange {
            start_utf8: offset,
            end_utf8: node_end,
        });
    }

    let mut child_offset = offset;
    for child in node.children() {
        collect_enclosing_selection_ranges(
            child,
            child_offset,
            selection_start,
            selection_end,
            text_length,
            ranges,
        );
        child_offset += child.len();
    }
}

fn label_at(text: &str, offset: usize) -> Option<String> {
    let root = parse(text);
    let mut labels = BTreeMap::new();
    let mut uses = BTreeMap::new();
    collect_references(&root, 0, text, &mut labels, &mut uses);
    labels
        .iter()
        .find(|(_, (start, end))| *start <= offset && offset <= *end)
        .map(|(name, _)| name.clone())
        .or_else(|| {
            uses.iter()
                .find(|(_, ranges)| {
                    ranges
                        .iter()
                        .any(|(start, end)| *start <= offset && offset <= *end)
                })
                .map(|(name, _)| name.clone())
        })
}

fn label_locations(
    session_files: &HashMap<String, String>,
    name: &str,
    include_uses: bool,
) -> Vec<SourceLocation> {
    let mut locations = Vec::new();
    for (path, text) in session_files {
        let root = parse(text);
        let mut labels = BTreeMap::new();
        let mut uses = BTreeMap::new();
        collect_references(&root, 0, text, &mut labels, &mut uses);
        if let Some((start, end)) = labels.get(name) {
            locations.push(SourceLocation {
                path: path.clone(),
                start_utf8: *start,
                end_utf8: *end,
            });
        }
        if include_uses {
            for (start, end) in uses.get(name).into_iter().flatten() {
                locations.push(SourceLocation {
                    path: path.clone(),
                    start_utf8: *start,
                    end_utf8: *end,
                });
            }
        }
    }
    locations
}

fn definition_for(
    session_files: &HashMap<String, String>,
    path: &str,
    offset: usize,
) -> Option<SourceLocation> {
    let text = session_files.get(path)?;
    if let Some(name) = label_at(text, offset) {
        return label_locations(session_files, &name, false).into_iter().next();
    }
    let world = build_completion_world(session_files, path, text)?;
    let source = world.source(world.main()).ok()?;
    semantic_definition_at(&world, &source, offset)
}

fn references_for(
    session_files: &HashMap<String, String>,
    path: &str,
    offset: usize,
) -> Vec<SourceLocation> {
    let Some(text) = session_files.get(path) else {
        return Vec::new();
    };
    if let Some(name) = label_at(text, offset) {
        let mut locations = label_locations(session_files, &name, true);
        locations.sort_by(|a, b| (&a.path, a.start_utf8).cmp(&(&b.path, b.start_utf8)));
        locations.dedup();
        return locations;
    }

    let Some(world) = build_completion_world(session_files, path, text) else {
        return Vec::new();
    };
    let Ok(source) = world.source(world.main()) else {
        return Vec::new();
    };
    let requested = semantic_definition_at(&world, &source, offset).or_else(|| {
        let range = syntax_range_at(&source, offset, SyntaxKind::Ident)?;
        Some(project_source_location(&world, source.id(), range))
    });
    let Some(requested) = requested else {
        return Vec::new();
    };

    let mut locations = Vec::new();
    for source in world.sources.values() {
        let mut ranges = Vec::new();
        collect_syntax_ranges(source.root(), 0, SyntaxKind::Ident, &mut ranges);
        for range in ranges {
            let own = project_source_location(&world, source.id(), range.clone());
            let resolved = semantic_definition_at(&world, source, range.end)
                .or_else(|| semantic_definition_at(&world, source, range.start));
            if own == requested || resolved.as_ref() == Some(&requested) {
                locations.push(own);
            }
        }
    }
    locations.sort_by(|a, b| (&a.path, a.start_utf8).cmp(&(&b.path, b.start_utf8)));
    locations.dedup();
    locations
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum RenameTargetKind {
    Identifier,
    Label,
}

#[derive(Clone, Debug, Eq, PartialEq)]
struct RenameTarget {
    kind: RenameTargetKind,
    name: String,
    range: std::ops::Range<usize>,
}

impl RenameTarget {
    fn preparation(&self) -> RenamePreparation {
        RenamePreparation {
            start_utf8: self.range.start,
            end_utf8: self.range.end,
            placeholder: self.name.clone(),
        }
    }
}

fn label_rename_target_at(text: &str, offset: usize) -> Option<RenameTarget> {
    let root = parse(text);
    let mut labels = BTreeMap::new();
    let mut uses = BTreeMap::new();
    collect_references(&root, 0, text, &mut labels, &mut uses);

    if let Some((name, (start, end))) = labels
        .iter()
        .find(|(_, (start, end))| *start <= offset && offset <= *end)
    {
        let name_start = start.saturating_add(1);
        return Some(RenameTarget {
            kind: RenameTargetKind::Label,
            name: name.clone(),
            range: name_start..name_start.saturating_add(name.len()).min(*end),
        });
    }

    uses.iter().find_map(|(name, ranges)| {
        let (start, end) = ranges
            .iter()
            .find(|(start, end)| *start <= offset && offset <= *end)?;
        let name_start = start.saturating_add(1);
        Some(RenameTarget {
            kind: RenameTargetKind::Label,
            name: name.clone(),
            range: name_start..name_start.saturating_add(name.len()).min(*end),
        })
    })
}

fn rename_target_for(
    session_files: &HashMap<String, String>,
    path: &str,
    offset: usize,
) -> Option<RenameTarget> {
    let text = session_files.get(path)?;
    if let Some(target) = label_rename_target_at(text, offset) {
        return Some(target);
    }

    let world = build_completion_world(session_files, path, text)?;
    let source = world.source(world.main()).ok()?;
    let range = syntax_range_at(&source, offset, SyntaxKind::Ident)?;
    let name = text.get(range.clone())?;
    if !is_ident(name) {
        return None;
    }
    match semantic_ide_definition_at(&world, &source, offset) {
        Some(IdeDefinition::Span(_)) => Some(RenameTarget {
            kind: RenameTargetKind::Identifier,
            name: name.to_string(),
            range,
        }),
        Some(IdeDefinition::File(_) | IdeDefinition::Std(_)) | None => None,
    }
}

fn label_name_locations(
    session_files: &HashMap<String, String>,
    name: &str,
) -> Vec<SourceLocation> {
    let mut locations = Vec::new();
    for (path, text) in session_files {
        let root = parse(text);
        let mut labels = BTreeMap::new();
        let mut uses = BTreeMap::new();
        collect_references(&root, 0, text, &mut labels, &mut uses);
        if let Some((start, end)) = labels.get(name) {
            let name_start = start.saturating_add(1);
            locations.push(SourceLocation {
                path: path.clone(),
                start_utf8: name_start,
                end_utf8: name_start.saturating_add(name.len()).min(*end),
            });
        }
        for (start, end) in uses.get(name).into_iter().flatten() {
            let name_start = start.saturating_add(1);
            locations.push(SourceLocation {
                path: path.clone(),
                start_utf8: name_start,
                end_utf8: name_start.saturating_add(name.len()).min(*end),
            });
        }
    }
    locations.sort_by(|a, b| (&a.path, a.start_utf8).cmp(&(&b.path, b.start_utf8)));
    locations.dedup();
    locations
}

fn rename_for(
    session_files: &HashMap<String, String>,
    path: &str,
    offset: usize,
    new_name: &str,
) -> Option<WorkspaceTextEdit> {
    let target = rename_target_for(session_files, path, offset)?;
    let valid_name = match target.kind {
        RenameTargetKind::Identifier => is_ident(new_name),
        RenameTargetKind::Label => is_valid_label_literal_id(new_name),
    };
    if !valid_name || new_name == target.name {
        return None;
    }

    let locations = match target.kind {
        RenameTargetKind::Identifier => references_for(session_files, path, offset),
        RenameTargetKind::Label => label_name_locations(session_files, &target.name),
    };
    let mut edits_by_path: BTreeMap<String, Vec<FormatEdit>> = BTreeMap::new();
    for location in locations {
        let Some(text) = session_files.get(&location.path) else { continue };
        if text.get(location.start_utf8..location.end_utf8) != Some(target.name.as_str()) {
            continue;
        }
        edits_by_path
            .entry(location.path)
            .or_default()
            .push(FormatEdit {
                start_utf8: location.start_utf8,
                end_utf8: location.end_utf8,
                text: new_name.to_string(),
            });
    }

    let files = edits_by_path
        .into_iter()
        .map(|(path, mut edits)| {
            edits.sort_by_key(|edit| (edit.start_utf8, edit.end_utf8));
            edits.dedup();
            FileTextEdits { path, edits }
        })
        .filter(|file| !file.edits.is_empty())
        .collect::<Vec<_>>();
    (!files.is_empty()).then_some(WorkspaceTextEdit { files })
}

fn code_actions_for(path: &str, text: &str, start: usize, end: usize) -> Vec<CodeAction> {
    let mut start = clamp_to_char_boundary(text, start);
    let mut end = clamp_to_char_boundary(text, end);
    if end < start {
        std::mem::swap(&mut start, &mut end);
    }

    let source = Source::detached(text);
    let cursor = start.min(text.len());
    let mut actions = Vec::new();

    if start < end && selection_can_be_wrapped(&source, start, end) {
        if let Some(selected) = text.get(start..end) {
            push_code_action(
                &mut actions,
                "Wrap with content block",
                "refactor.rewrite",
                FormatEdit {
                    start_utf8: start,
                    end_utf8: end,
                    text: format!("#[{selected}]"),
                },
                text,
            );
        }
    }

    if let Some(range) = syntax_range_at(&source, cursor, SyntaxKind::Heading) {
        heading_code_actions(text, range, &mut actions);
    }
    if let Some(range) = syntax_range_at(&source, cursor, SyntaxKind::Equation) {
        equation_code_actions(text, range, &mut actions);
    }
    if let Some(range) = syntax_range_at(&source, cursor, SyntaxKind::Str) {
        path_code_actions(path, text, range, &mut actions);
    }

    actions
}

fn push_code_action(
    actions: &mut Vec<CodeAction>,
    title: &str,
    kind: &str,
    edit: FormatEdit,
    original: &str,
) {
    if original.get(edit.start_utf8..edit.end_utf8) == Some(edit.text.as_str()) {
        return;
    }
    actions.push(CodeAction {
        id: format!("{title}:{}:{}", edit.start_utf8, edit.end_utf8),
        title: title.to_string(),
        kind: kind.to_string(),
        is_preferred: false,
        edit,
    });
}

fn selection_can_be_wrapped(source: &Source, start: usize, end: usize) -> bool {
    let probe_end = end.saturating_sub(1).max(start);
    let in_equation = syntax_range_at(source, start, SyntaxKind::Equation)
        .is_some_and(|range| range.start <= start && probe_end < range.end);
    if in_equation {
        return true;
    }

    let safe_markup_kinds = [
        SyntaxKind::Text,
        SyntaxKind::Space,
        SyntaxKind::Linebreak,
        SyntaxKind::Parbreak,
        SyntaxKind::Escape,
        SyntaxKind::Shorthand,
        SyntaxKind::SmartQuote,
    ];
    safe_markup_kinds.into_iter().any(|kind| {
        syntax_range_at(source, start, kind)
            .is_some_and(|range| range.start <= start && probe_end < range.end)
    })
}

fn heading_code_actions(
    text: &str,
    range: std::ops::Range<usize>,
    actions: &mut Vec<CodeAction>,
) {
    let Some(heading) = text.get(range.clone()) else { return };
    let depth = heading.bytes().take_while(|byte| *byte == b'=').count();
    if depth == 0 {
        return;
    }
    let marker_end = range.start + depth;
    if depth > 1 {
        push_code_action(
            actions,
            "Decrease depth of heading",
            "refactor.rewrite",
            FormatEdit {
                start_utf8: range.start,
                end_utf8: marker_end,
                text: "=".repeat(depth - 1),
            },
            text,
        );
    }
    push_code_action(
        actions,
        "Increase depth of heading",
        "refactor.rewrite",
        FormatEdit {
            start_utf8: range.start,
            end_utf8: marker_end,
            text: "=".repeat(depth + 1),
        },
        text,
    );
}

fn equation_code_actions(
    text: &str,
    range: std::ops::Range<usize>,
    actions: &mut Vec<CodeAction>,
) {
    let Some(equation) = text.get(range.clone()) else { return };
    let Some(first_dollar) = equation.find('$') else { return };
    let Some(last_dollar) = equation.rfind('$') else { return };
    if first_dollar == last_dollar {
        return;
    }
    let Some(interior) = equation.get(first_dollar + 1..last_dollar) else { return };
    let body = interior.trim();
    let is_block = interior != body;

    let punctuation = text
        .get(range.end..)
        .and_then(|suffix| suffix.chars().next())
        .filter(|character| character.is_ascii_punctuation());

    let replacement = |separator: &str| {
        let mut rewritten = String::with_capacity(equation.len() + 4);
        rewritten.push('$');
        rewritten.push_str(separator);
        rewritten.push_str(body);
        if !separator.is_empty() {
            if let Some(character) = punctuation {
                rewritten.push(character);
            }
        }
        rewritten.push_str(separator);
        rewritten.push('$');
        rewritten
    };
    let edited_end = range.end + punctuation.map(char::len_utf8).unwrap_or_default();

    if is_block {
        push_code_action(
            actions,
            "Convert to inline equation",
            "refactor.rewrite",
            FormatEdit {
                start_utf8: range.start,
                end_utf8: range.end,
                text: replacement(""),
            },
            text,
        );
    } else {
        push_code_action(
            actions,
            "Convert to block equation",
            "refactor.rewrite",
            FormatEdit {
                start_utf8: range.start,
                end_utf8: edited_end,
                text: replacement(" "),
            },
            text,
        );
    }
    push_code_action(
        actions,
        "Convert to multiple-line block equation",
        "refactor.rewrite",
        FormatEdit {
            start_utf8: range.start,
            end_utf8: edited_end,
            text: replacement("\n"),
        },
        text,
    );
}

fn path_code_actions(
    source_path: &str,
    text: &str,
    range: std::ops::Range<usize>,
    actions: &mut Vec<CodeAction>,
) {
    let Some(raw) = text.get(range.clone()) else { return };
    let Some(value) = raw.strip_prefix('"').and_then(|value| value.strip_suffix('"')) else {
        return;
    };
    if value.starts_with('@')
        || value.contains(char::from(92))
        || (!value.contains('/') && Path::new(value).extension().is_none())
    {
        return;
    }

    let (title, rewritten) = if value.starts_with('/') {
        let Some(relative) = package_relative_path(source_path, value) else { return };
        ("Convert to relative path", relative)
    } else {
        let Some(absolute) = package_absolute_path(source_path, value) else { return };
        ("Convert to absolute path", absolute)
    };
    push_code_action(
        actions,
        title,
        "refactor.rewrite",
        FormatEdit {
            start_utf8: range.start,
            end_utf8: range.end,
            text: format!("{rewritten:?}"),
        },
        text,
    );
}

fn package_absolute_path(source_path: &str, relative: &str) -> Option<String> {
    let mut components = source_path
        .trim_start_matches('/')
        .split('/')
        .filter(|component| !component.is_empty())
        .collect::<Vec<_>>();
    components.pop();
    for component in relative.split('/') {
        match component {
            "" | "." => {}
            ".." => {
                components.pop()?;
            }
            component => components.push(component),
        }
    }
    Some(format!("/{}", components.join("/")))
}

fn package_relative_path(source_path: &str, absolute: &str) -> Option<String> {
    let mut source = source_path
        .trim_start_matches('/')
        .split('/')
        .filter(|component| !component.is_empty())
        .collect::<Vec<_>>();
    source.pop();
    let target = absolute
        .trim_start_matches('/')
        .split('/')
        .filter(|component| !component.is_empty())
        .collect::<Vec<_>>();
    if target.is_empty() {
        return None;
    }
    let common = source
        .iter()
        .zip(target.iter())
        .take_while(|(source, target)| source == target)
        .count();
    let mut relative = vec![".."; source.len().saturating_sub(common)];
    relative.extend_from_slice(&target[common..]);
    Some(relative.join("/"))
}

fn format_for(
    _path: &str,
    text: &str,
    start: usize,
    end: usize,
    selection_only: bool,
) -> Option<FormatEdit> {
    let source = typst_syntax_format::Source::detached(text);
    let formatter = typstyle_core::Typstyle::new(typstyle_core::Config::default());

    if selection_only {
        let mut start = start.min(text.len());
        let mut end = end.max(start).min(text.len());
        while start > 0 && !text.is_char_boundary(start) {
            start -= 1;
        }
        while end > start && !text.is_char_boundary(end) {
            end -= 1;
        }
        let result = formatter.format_source_range(source, start..end).ok()?;
        if text.get(result.source_range.clone())? == result.content {
            return None;
        }
        return Some(FormatEdit {
            start_utf8: result.source_range.start,
            end_utf8: result.source_range.end,
            text: result.content,
        });
    }

    let formatted = formatter.format_source(source).render().ok()?;
    minimal_format_edit(text, &formatted)
}

fn minimal_format_edit(old: &str, new: &str) -> Option<FormatEdit> {
    if old == new {
        return None;
    }
    let mut prefix = old
        .bytes()
        .zip(new.bytes())
        .take_while(|(old, new)| old == new)
        .count();
    while prefix > 0 && (!old.is_char_boundary(prefix) || !new.is_char_boundary(prefix)) {
        prefix -= 1;
    }
    let mut suffix = old[prefix..]
        .bytes()
        .rev()
        .zip(new[prefix..].bytes().rev())
        .take_while(|(old, new)| old == new)
        .count();
    while suffix > 0
        && (!old.is_char_boundary(old.len() - suffix)
            || !new.is_char_boundary(new.len() - suffix))
    {
        suffix -= 1;
    }
    Some(FormatEdit {
        start_utf8: prefix,
        end_utf8: old.len() - suffix,
        text: new[prefix..new.len() - suffix].to_string(),
    })
}

/// Runs `typst-ide` autocompletion at `offset` and converts the results into the
/// FFI completion shape the editor consumes. `root` (the workspace mirror)
/// supplies the real font book so font-family completions match what a compile
/// resolves; an unchanged root costs one directory walk per request.
fn autocomplete_completions(
    session_files: &HashMap<String, String>,
    root: &str,
    main_path: &str,
    text: &str,
    offset: usize,
    document: Option<&PagedDocument>,
) -> Vec<Completion> {
    let Some(mut world) = build_completion_world(session_files, main_path, text) else {
        return Vec::new();
    };
    if !root.is_empty() {
        world.fonts = fonts_for_root(Path::new(root));
    }
    let Ok(source) = world.source(world.main()) else {
        return Vec::new();
    };

    // `explicit = false`: only complete where the user is genuinely in the
    // middle of an identifier, field access, reference, etc. This keeps plain
    // prose clean — typing a word mid-sentence yields no completions.
    let Some((from, items)) = autocomplete(&world, document, &source, offset, false)
    else {
        return Vec::new();
    };

    items
        .into_iter()
        .map(|item| convert_ide_completion(item, from, offset))
        .collect()
}

/// Converts a `typst-ide` completion into the FFI [`Completion`].
fn convert_ide_completion(item: IdeCompletion, from: usize, cursor: usize) -> Completion {
    let label = item.label.to_string();
    let apply = item
        .apply
        .map(|apply| apply.to_string())
        .unwrap_or_else(|| label.clone());
    let kind = match item.kind {
        IdeCompletionKind::Syntax => "keyword",
        IdeCompletionKind::Func => "function",
        IdeCompletionKind::Type => "type",
        IdeCompletionKind::Param => "field",
        IdeCompletionKind::Constant => "constant",
        IdeCompletionKind::Path => "file",
        IdeCompletionKind::Package => "module",
        IdeCompletionKind::Label => "reference",
        IdeCompletionKind::Font => "text",
        IdeCompletionKind::Symbol(_) => "constant",
    };

    Completion {
        label: label.clone(),
        detail: item
            .detail
            .map(|detail| detail.to_string())
            .unwrap_or_else(|| "Typst".to_string()),
        insert_text: lsp_snippet_from_typst(&apply),
        insert_text_format: "snippet".to_string(),
        replace_start_utf8: from,
        replace_end_utf8: cursor,
        filter_text: label.clone(),
        sort_text: label,
        documentation: String::new(),
        kind: kind.to_string(),
    }
}

/// Rewrites typst's snippet placeholders (`${}`, `${name}`, `${1 < 2}`) into the
/// numbered LSP form (`${1:}`, `${1:name}`, `${1:1 < 2}`) understood by the
/// editor's snippet resolver, so the first placeholder becomes the cursor. A
/// placeholder already in numbered form (`${2:x}`) is passed through untouched.
/// Literal text (including the `{`/`}` of code blocks) is preserved verbatim.
fn lsp_snippet_from_typst(apply: &str) -> String {
    let mut out = String::new();
    let mut counter = 1u32;
    let mut rest = apply;
    while let Some(pos) = rest.find("${") {
        out.push_str(&rest[..pos]);
        let after = &rest[pos + 2..];
        let Some(close) = after.find('}') else {
            out.push_str("${");
            rest = after;
            continue;
        };
        let inner = &after[..close];
        let digits = inner.bytes().take_while(u8::is_ascii_digit).count();
        let already_numbered =
            digits > 0 && (digits == inner.len() || inner.as_bytes()[digits] == b':');
        if already_numbered {
            out.push_str("${");
            out.push_str(inner);
            out.push('}');
        } else {
            out.push_str(&format!("${{{counter}:{inner}}}"));
            counter += 1;
        }
        rest = &after[close + 1..];
    }
    out.push_str(rest);
    out
}

struct PathCompletionContext {
    replace_start_utf8: usize,
    replace_end_utf8: usize,
    kind: PathCompletionKind,
}

#[derive(Clone, Copy, Debug)]
enum PathCompletionKind {
    Image,
    TypstSource,
}

fn path_completion_context(text: &str, utf8_offset: usize) -> Option<PathCompletionContext> {
    let prefix = text.get(..utf8_offset)?;
    let line_start = prefix.rfind('\n').map(|index| index + 1).unwrap_or(0);
    let line_prefix = &prefix[line_start..];
    if unescaped_quote_count(line_prefix) % 2 == 0 {
        return None;
    }
    let quote_in_line = line_prefix.rfind('"')?;
    let quote_start = line_start + quote_in_line;
    if is_escaped_quote(prefix.as_bytes(), quote_start) {
        return None;
    }

    let before_quote = &text[line_start..quote_start];
    let kind = if before_quote.contains("#image") {
        PathCompletionKind::Image
    } else if before_quote.contains("#include") || before_quote.contains("#import") {
        PathCompletionKind::TypstSource
    } else {
        return None;
    };

    Some(PathCompletionContext {
        replace_start_utf8: quote_start + 1,
        replace_end_utf8: utf8_offset,
        kind,
    })
}

fn path_completions(
    workspace_paths: &[String],
    text: &str,
    context: PathCompletionContext,
    package_path: &str,
    package_cache_path: &str,
) -> Vec<Completion> {
    let typed = text
        .get(context.replace_start_utf8..context.replace_end_utf8)
        .unwrap_or("");

    if matches!(context.kind, PathCompletionKind::TypstSource) && typed.starts_with('@') {
        let packages = installed_package_completions(package_path, package_cache_path, &context);
        if !packages.is_empty() {
            lsp_debug(format!(
                "path completions returning package specs count={} labels=[{}]",
                packages.len(),
                completion_labels(&packages)
            ));
            return packages;
        }
        lsp_debug("path completions no installed package specs matched; falling back to workspace paths");
    }

    let completions = workspace_paths
        .iter()
        .filter(|path| path_matches_completion_kind(path, context.kind))
        .map(|path| Completion {
            label: path.clone(),
            detail: "Package File".to_string(),
            insert_text: path.clone(),
            insert_text_format: "plain_text".to_string(),
            replace_start_utf8: context.replace_start_utf8,
            replace_end_utf8: context.replace_end_utf8,
            filter_text: path.clone(),
            sort_text: path.clone(),
            documentation: "Insert a package-relative file path.".to_string(),
            kind: "file".to_string(),
        })
        .collect::<Vec<_>>();
    lsp_debug(format!(
        "path completions workspace count={} labels=[{}]",
        completions.len(),
        completion_labels(&completions)
    ));
    completions
}

fn path_matches_completion_kind(path: &str, kind: PathCompletionKind) -> bool {
    let lower = path.to_ascii_lowercase();
    match kind {
        PathCompletionKind::Image => {
            matches!(
                lower.rsplit('.').next(),
                Some("png" | "jpg" | "jpeg" | "gif" | "svg" | "webp" | "bmp" | "tif" | "tiff")
            )
        }
        PathCompletionKind::TypstSource => lower.ends_with(".typ"),
    }
}

fn unescaped_quote_count(text: &str) -> usize {
    let mut count = 0;
    let mut escaped = false;
    for character in text.chars() {
        if escaped {
            escaped = false;
            continue;
        }
        if character == '\\' {
            escaped = true;
            continue;
        }
        if character == '"' {
            count += 1;
        }
    }
    count
}

#[derive(Clone, Debug, Eq, Hash, PartialEq)]
struct PackageSpecParts {
    namespace: String,
    name: String,
    version: String,
}

impl PackageSpecParts {
    fn label(&self) -> String {
        format!("@{}/{}:{}", self.namespace, self.name, self.version)
    }
}

#[derive(Clone, Debug)]
struct PackageImport {
    spec: PackageSpecParts,
    module_name: Option<String>,
    wildcard: bool,
    items: Vec<String>,
}

struct PackageImportListCompletionContext {
    spec: PackageSpecParts,
    replace_start_utf8: usize,
    replace_end_utf8: usize,
}

#[derive(Clone, Debug)]
struct PackageExport {
    name: String,
    kind: String,
    documentation: String,
    signature: Option<PackageSignature>,
}

#[derive(Clone, Debug)]
struct PackageSignature {
    label: String,
    parameters: Vec<String>,
}

fn installed_package_completions(
    package_path: &str,
    package_cache_path: &str,
    context: &PathCompletionContext,
) -> Vec<Completion> {
    let mut specs = BTreeMap::<String, PackageSpecParts>::new();
    for root in [package_path, package_cache_path] {
        collect_installed_package_specs(Path::new(root), &mut specs);
    }
    lsp_debug(format!(
        "installed package specs local='{}' cache='{}' count={}",
        package_path,
        package_cache_path,
        specs.len()
    ));

    specs
        .into_values()
        .map(|spec| {
            let label = spec.label();
            Completion {
                label: label.clone(),
                detail: "Installed Typst Package".to_string(),
                insert_text: label.clone(),
                insert_text_format: "plain_text".to_string(),
                replace_start_utf8: context.replace_start_utf8,
                replace_end_utf8: context.replace_end_utf8,
                filter_text: label.clone(),
                sort_text: label.clone(),
                documentation: "Insert an installed Typst package spec.".to_string(),
                kind: "module".to_string(),
            }
        })
        .collect()
}

fn collect_installed_package_specs(root: &Path, specs: &mut BTreeMap<String, PackageSpecParts>) {
    let Ok(namespaces) = fs::read_dir(root) else {
        return;
    };

    for namespace in namespaces.flatten() {
        let namespace_path = namespace.path();
        if !namespace_path.is_dir() {
            continue;
        }
        let namespace_name = namespace.file_name().to_string_lossy().to_string();
        let Ok(packages) = fs::read_dir(&namespace_path) else {
            continue;
        };

        for package in packages.flatten() {
            let package_path = package.path();
            if !package_path.is_dir() {
                continue;
            }
            let package_name = package.file_name().to_string_lossy().to_string();
            let Ok(versions) = fs::read_dir(&package_path) else {
                continue;
            };

            for version in versions.flatten() {
                let version_path = version.path();
                if !version_path.is_dir() || !version_path.join("typst.toml").is_file() {
                    continue;
                }
                let spec = PackageSpecParts {
                    namespace: namespace_name.clone(),
                    name: package_name.clone(),
                    version: version.file_name().to_string_lossy().to_string(),
                };
                specs.insert(spec.label(), spec);
            }
        }
    }
}

fn package_import_list_completion_context(
    text: &str,
    utf8_offset: usize,
) -> Option<PackageImportListCompletionContext> {
    let prefix = text.get(..utf8_offset)?;
    let line_start = prefix.rfind('\n').map(|index| index + 1).unwrap_or(0);
    let line_prefix = prefix.get(line_start..)?;
    let import_start = line_prefix.find("#import")?;
    let rest_start = import_start + "#import".len();
    let rest_with_space = line_prefix.get(rest_start..)?;
    let rest = rest_with_space.trim_start();
    let rest_leading_space = rest_with_space.len() - rest.len();
    let rest_absolute_start = line_start + rest_start + rest_leading_space;
    let (import_path, suffix) = read_quoted_string(rest)?;
    let spec = parse_package_spec(import_path)?;
    let suffix_absolute_start = rest_absolute_start + rest.len() - suffix.len();
    let colon = suffix.find(':')?;
    let after_colon_start = colon + 1;
    let after_colon = suffix.get(after_colon_start..)?;
    let last_separator = after_colon.rfind(',').map(|index| index + 1).unwrap_or(0);
    let item_prefix = after_colon.get(last_separator..)?;
    let item_leading_space = item_prefix.len() - item_prefix.trim_start().len();
    let replace_start_utf8 =
        suffix_absolute_start + after_colon_start + last_separator + item_leading_space;

    Some(PackageImportListCompletionContext {
        spec,
        replace_start_utf8,
        replace_end_utf8: utf8_offset,
    })
}

fn package_import_item_completions(
    context: PackageImportListCompletionContext,
    package_path: &str,
    package_cache_path: &str,
) -> Vec<Completion> {
    let Some(package_root) = package_root_for_spec(&context.spec, package_path, package_cache_path)
    else {
        lsp_debug(format!(
            "package import-list root missing spec={} local='{}' cache='{}'",
            context.spec.label(),
            package_path,
            package_cache_path
        ));
        return Vec::new();
    };
    let exports = package_exports(&package_root);
    lsp_debug(format!(
        "package import-list exports spec={} root='{}' count={}",
        context.spec.label(),
        package_root.display(),
        exports.len()
    ));
    exports
        .into_values()
        .map(|export| Completion {
            label: export.name.clone(),
            detail: format!("{} export", context.spec.name),
            insert_text: export.name.clone(),
            insert_text_format: "plain_text".to_string(),
            replace_start_utf8: context.replace_start_utf8,
            replace_end_utf8: context.replace_end_utf8,
            filter_text: export.name.clone(),
            sort_text: export.name.clone(),
            documentation: if export.documentation.is_empty() {
                format!("Imported from {}.", context.spec.label())
            } else {
                export.documentation
            },
            kind: export.kind,
        })
        .collect()
}

fn package_symbol_completions(
    text: &str,
    replacement: std::ops::Range<usize>,
    package_path: &str,
    package_cache_path: &str,
) -> Vec<Completion> {
    let imports = package_imports_in_text(text);
    if imports.is_empty() {
        lsp_debug("package symbols no package imports found");
        return Vec::new();
    }

    let receiver = dot_receiver_before(text, replacement.start);
    lsp_debug(format!(
        "package symbols imports={} receiver={:?} replace={}..{}",
        imports.len(),
        receiver,
        replacement.start,
        replacement.end
    ));
    let mut completions = BTreeMap::<String, Completion>::new();

    for import in imports {
        let Some(package_root) =
            package_root_for_spec(&import.spec, package_path, package_cache_path)
        else {
            lsp_debug(format!(
                "package symbols root missing spec={} local='{}' cache='{}'",
                import.spec.label(),
                package_path,
                package_cache_path
            ));
            continue;
        };
        let exports = package_exports(&package_root);
        lsp_debug(format!(
            "package symbols spec={} root='{}' exports={} module={:?} wildcard={} items={:?}",
            import.spec.label(),
            package_root.display(),
            exports.len(),
            import.module_name,
            import.wildcard,
            import.items
        ));

        if let Some(receiver) = &receiver {
            if import.module_name.as_deref() != Some(receiver.as_str()) {
                continue;
            }
            for export in exports.values() {
                insert_package_export_completion(
                    &mut completions,
                    export,
                    replacement.clone(),
                    &import.spec,
                );
            }
            continue;
        }

        if let Some(module_name) = &import.module_name {
            completions.entry(module_name.clone()).or_insert_with(|| Completion {
                label: module_name.clone(),
                detail: "Typst Package".to_string(),
                insert_text: module_name.clone(),
                insert_text_format: "plain_text".to_string(),
                replace_start_utf8: replacement.start,
                replace_end_utf8: replacement.end,
                filter_text: module_name.clone(),
                sort_text: module_name.clone(),
                documentation: format!("Imported module from {}.", import.spec.label()),
                kind: "module".to_string(),
            });
        }

        if import.wildcard {
            for export in exports.values() {
                insert_package_export_completion(
                    &mut completions,
                    export,
                    replacement.clone(),
                    &import.spec,
                );
            }
        }

        for item in &import.items {
            let export = exports.get(item).cloned().unwrap_or_else(|| PackageExport {
                name: item.clone(),
                kind: "variable".to_string(),
                documentation: String::new(),
                signature: None,
            });
            insert_package_export_completion(
                &mut completions,
                &export,
                replacement.clone(),
                &import.spec,
            );
        }
    }

    completions.into_values().collect()
}

fn insert_package_export_completion(
    completions: &mut BTreeMap<String, Completion>,
    export: &PackageExport,
    replacement: std::ops::Range<usize>,
    spec: &PackageSpecParts,
) {
    let (insert_text, insert_text_format) = if export.kind == "function" {
        (
            export
                .signature
                .as_ref()
                .map(|_| format!("{}($0)", export.name))
                .unwrap_or_else(|| export.name.clone()),
            export
                .signature
                .as_ref()
                .map(|_| "snippet")
                .unwrap_or("plain_text"),
        )
    } else {
        (export.name.clone(), "plain_text")
    };
    completions.entry(export.name.clone()).or_insert_with(|| Completion {
        label: export.name.clone(),
        detail: format!("{} export", spec.name),
        insert_text,
        insert_text_format: insert_text_format.to_string(),
        replace_start_utf8: replacement.start,
        replace_end_utf8: replacement.end,
        filter_text: export.name.clone(),
        sort_text: export.name.clone(),
        documentation: if export.documentation.is_empty() {
            format!("Imported from {}.", spec.label())
        } else {
            export.documentation.clone()
        },
        kind: export.kind.clone(),
    });
}

fn dot_receiver_before(text: &str, utf8_offset: usize) -> Option<String> {
    let before = text.get(..utf8_offset)?.trim_end();
    let before_dot = before.strip_suffix('.')?;
    let start = before_dot
        .char_indices()
        .rev()
        .find_map(|(index, character)| (!is_typst_identifier_char(character)).then_some(index + character.len_utf8()))
        .unwrap_or(0);
    let receiver = before_dot.get(start..)?.trim();
    (!receiver.is_empty()).then(|| receiver.to_string())
}

fn package_imports_in_text(text: &str) -> Vec<PackageImport> {
    text.lines()
        .filter_map(package_import_from_line)
        .collect::<Vec<_>>()
}

fn package_import_from_line(line: &str) -> Option<PackageImport> {
    let line = strip_line_comment(line);
    let import_start = line.find("#import")?;
    let rest = line.get(import_start + "#import".len()..)?.trim_start();
    let (import_path, suffix) = read_quoted_string(rest)?;
    let spec = parse_package_spec(import_path)?;
    let alias = parse_import_alias(suffix);
    let import_list = suffix.find(':').and_then(|index| suffix.get(index + 1..));
    let wildcard = import_list.is_some_and(|list| list.contains('*'));
    let items = import_list
        .map(parse_import_items)
        .unwrap_or_default()
        .into_iter()
        .filter(|item| item != "*")
        .collect::<Vec<_>>();
    let module_name = alias.or_else(|| import_list.is_none().then(|| spec.name.clone()));

    Some(PackageImport {
        spec,
        module_name,
        wildcard,
        items,
    })
}

fn parse_package_spec(value: &str) -> Option<PackageSpecParts> {
    let value = value.strip_prefix('@')?;
    let (namespace, rest) = value.split_once('/')?;
    let (name, version) = rest.split_once(':')?;
    if namespace.is_empty() || name.is_empty() || version.is_empty() {
        return None;
    }

    Some(PackageSpecParts {
        namespace: namespace.to_string(),
        name: name.to_string(),
        version: version.to_string(),
    })
}

fn package_root_for_spec(
    spec: &PackageSpecParts,
    package_path: &str,
    package_cache_path: &str,
) -> Option<PathBuf> {
    [package_path, package_cache_path]
        .into_iter()
        .map(|root| {
            Path::new(root)
                .join(&spec.namespace)
                .join(&spec.name)
                .join(&spec.version)
        })
        .find(|root| root.join("typst.toml").is_file())
}

fn package_exports(package_root: &Path) -> BTreeMap<String, PackageExport> {
    let entrypoint = package_entrypoint(package_root).unwrap_or_else(|| PathBuf::from("src/lib.typ"));
    let mut visited = HashSet::new();
    collect_exports_from_module(package_root, &entrypoint, &mut visited)
}

fn package_entrypoint(package_root: &Path) -> Option<PathBuf> {
    let manifest = fs::read_to_string(package_root.join("typst.toml")).ok()?;
    read_toml_string_field(&manifest, "entrypoint").map(PathBuf::from)
}

fn read_toml_string_field(text: &str, key: &str) -> Option<String> {
    for line in text.lines() {
        let line = strip_line_comment(line).trim();
        let Some((line_key, value)) = line.split_once('=') else {
            continue;
        };
        if line_key.trim() != key {
            continue;
        }
        let value = value.trim();
        return read_quoted_string(value).map(|(value, _)| value.to_string());
    }
    None
}

fn collect_exports_from_module(
    package_root: &Path,
    module_path: &Path,
    visited: &mut HashSet<PathBuf>,
) -> BTreeMap<String, PackageExport> {
    let absolute_path = package_root.join(module_path);
    let Ok(canonical_path) = absolute_path.canonicalize() else {
        return BTreeMap::new();
    };
    if !visited.insert(canonical_path.clone()) {
        return BTreeMap::new();
    }

    let Ok(text) = fs::read_to_string(&canonical_path) else {
        return BTreeMap::new();
    };
    let current_dir = module_path.parent().unwrap_or_else(|| Path::new(""));
    let mut exports = BTreeMap::<String, PackageExport>::new();
    let mut docs = Vec::<String>::new();

    let mut lines = text.lines().peekable();
    while let Some(line) = lines.next() {
        let unstripped = line.trim_start();
        if let Some(doc) = unstripped.strip_prefix("///") {
            docs.push(doc.trim().to_string());
            continue;
        }

        let stripped = strip_line_comment(line);
        let trimmed = stripped.trim_start();

        if let Some(relative_import) = relative_import_from_line(trimmed) {
            let target = current_dir.join(&relative_import.path);
            let target_exports = collect_exports_from_module(package_root, &target, visited);
            if relative_import.wildcard {
                exports.extend(target_exports.clone());
            }
            for item in relative_import.items {
                if let Some(export) = target_exports.get(&item) {
                    exports.insert(item, export.clone());
                } else {
                    exports.insert(item.clone(), PackageExport {
                        name: item,
                        kind: "variable".to_string(),
                        documentation: String::new(),
                        signature: None,
                    });
                }
            }
            if let Some(module_name) = relative_import.module_name {
                exports.insert(module_name.clone(), PackageExport {
                    name: module_name,
                    kind: "module".to_string(),
                    documentation: String::new(),
                    signature: None,
                });
            }
            docs.clear();
            continue;
        }

        let mut statement = trimmed.to_string();
        if statement.contains("#let") {
            let mut paren_depth = paren_balance(&statement);
            while paren_depth > 0 {
                let Some(next_line) = lines.next() else {
                    break;
                };
                let next_trimmed = strip_line_comment(next_line).trim_start();
                statement.push('\n');
                statement.push_str(next_trimmed);
                paren_depth += paren_balance(next_trimmed);
            }
        }

        if let Some(let_exports) = let_exports_from_statement(&statement, format_doc_site_markup(&docs.join("\n"))) {
            for export in let_exports {
                exports.insert(export.name.clone(), export);
            }
            docs.clear();
            continue;
        }

        if !trimmed.is_empty() {
            docs.clear();
        }
    }

    exports
}

#[derive(Debug)]
struct RelativeImport {
    path: PathBuf,
    module_name: Option<String>,
    wildcard: bool,
    items: Vec<String>,
}

fn relative_import_from_line(line: &str) -> Option<RelativeImport> {
    let import_start = line.find("#import")?;
    let rest = line.get(import_start + "#import".len()..)?.trim_start();
    let (import_path, suffix) = read_quoted_string(rest)?;
    if import_path.starts_with('@') {
        return None;
    }
    let alias = parse_import_alias(suffix);
    let import_list = suffix.find(':').and_then(|index| suffix.get(index + 1..));
    let wildcard = import_list.is_some_and(|list| list.contains('*'));
    let items = import_list
        .map(parse_import_items)
        .unwrap_or_default()
        .into_iter()
        .filter(|item| item != "*")
        .collect::<Vec<_>>();
    let module_name = alias.or_else(|| import_list.is_none().then(|| module_name_for_import_path(import_path)));

    Some(RelativeImport {
        path: PathBuf::from(import_path),
        module_name,
        wildcard,
        items,
    })
}

/// Cleans doc-site macros out of package `///` documentation so the editor's
/// tooltip panels can render it. Package docs are written for the package's own
/// documentation generator (tidy and friends) and use helpers that mean nothing
/// here: `#short-or-long[a][b]` picks a wording per output, `#the-param[e][p]`
/// cross-references a parameter, `#example(..)` embeds a titled code example,
/// and bare illustration calls (`#stack(..)` demos) render figures. They are
/// rewritten to plain markdown: long wording, inline code, a titled fenced
/// example, and fenced code respectively.
fn format_doc_site_markup(doc: &str) -> String {
    let text = replace_bracket_macro(doc, "short-or-long", |_, long| long.to_string());
    let text = replace_bracket_macro(&text, "the-param", |receiver, parameter| {
        format!("`{receiver}.{parameter}`")
    });
    let text = replace_example_macros(&text);
    fence_standalone_calls(&text)
}

/// Replaces every `#name[first][second]` with `render(first, second)`.
fn replace_bracket_macro(
    text: &str,
    name: &str,
    mut render: impl FnMut(&str, &str) -> String,
) -> String {
    let marker = format!("#{name}[");
    let mut output = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(found) = rest.find(&marker) {
        let open = found + marker.len() - 1;
        let replaced = bracket_group(rest, open).and_then(|(first, after_first)| {
            rest[after_first..].starts_with('[').then(|| {
                bracket_group(rest, after_first)
                    .map(|(second, after_second)| (render(&first, &second), after_second))
            })?
        });
        match replaced {
            Some((rendered, after)) => {
                output.push_str(&rest[..found]);
                output.push_str(&rendered);
                rest = &rest[after..];
            }
            None => {
                output.push_str(&rest[..found + 1]);
                rest = &rest[found + 1..];
            }
        }
    }
    output.push_str(rest);
    output
}

/// Reads a `[..]` group starting at `open_index`; returns the content and the
/// index just past the closing bracket.
fn bracket_group(text: &str, open_index: usize) -> Option<(String, usize)> {
    let bytes = text.as_bytes();
    let mut depth = 0usize;
    let mut index = open_index;
    while index < bytes.len() {
        match bytes[index] {
            b'[' => depth += 1,
            b']' => {
                depth -= 1;
                if depth == 0 {
                    return Some((text[open_index + 1..index].to_string(), index + 1));
                }
            }
            _ => {}
        }
        index += 1;
    }
    None
}

/// Rewrites `#example(title: "..", ```lang .. ```)` calls into a titled,
/// fenced code block.
fn replace_example_macros(text: &str) -> String {
    let mut output = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(found) = rest.find("#example(") {
        let open = found + "#example".len();
        match matching_paren_end(rest, open) {
            Some(close) => {
                let call = &rest[open + 1..close];
                output.push_str(&rest[..found]);
                output.push_str(&render_example(call));
                rest = &rest[close + 1..];
            }
            None => {
                output.push_str(&rest[..found + 1]);
                rest = &rest[found + 1..];
            }
        }
    }
    output.push_str(rest);
    output
}

fn render_example(call: &str) -> String {
    let title = string_argument(call, "title:").unwrap_or_else(|| "Example".to_string());
    match raw_block_content(call) {
        Some(code) => format!("### {title}\n```typst\n{code}\n```"),
        None => format!("### {title}"),
    }
}

/// The value of a `name: "..."` argument inside a call body.
fn string_argument(call: &str, name: &str) -> Option<String> {
    let after = call.find(name)? + name.len();
    let rest = call.get(after..)?.trim_start();
    let (value, _) = read_quoted_string(rest)?;
    Some(value.to_string())
}

/// The content of the first raw block (``` .. ```) inside a call body, with a
/// leading language tag line stripped.
fn raw_block_content(call: &str) -> Option<String> {
    let start = call.find("```")?;
    let after = start + 3;
    let close = call.get(after..)?.find("```")? + after;
    let mut content = call.get(after..close)?;
    if let Some(newline) = content.find('\n') {
        let first_line = content[..newline].trim();
        if !first_line.is_empty() && first_line.chars().all(|c| c.is_ascii_alphanumeric()) {
            content = &content[newline + 1..];
        }
    }
    let trimmed = content.trim_matches('\n');
    (!trimmed.trim().is_empty()).then(|| trimmed.to_string())
}

/// The index of the `)` matching the `(` at `open_index`, skipping strings and
/// raw backtick regions.
fn matching_paren_end(text: &str, open_index: usize) -> Option<usize> {
    let bytes = text.as_bytes();
    let mut depth = 0i32;
    let mut in_string = false;
    let mut escaped = false;
    let mut raw_ticks = 0usize;
    let mut index = open_index;
    while index < bytes.len() {
        let byte = bytes[index];
        if raw_ticks > 0 {
            if byte == b'`' {
                let mut run = 0;
                while index + run < bytes.len() && bytes[index + run] == b'`' {
                    run += 1;
                }
                if run >= raw_ticks {
                    raw_ticks = 0;
                }
                index += run;
                continue;
            }
            index += 1;
            continue;
        }
        if in_string {
            if escaped {
                escaped = false;
            } else if byte == b'\\' {
                escaped = true;
            } else if byte == b'"' {
                in_string = false;
            }
            index += 1;
            continue;
        }
        match byte {
            b'"' => in_string = true,
            b'`' => {
                let mut run = 0;
                while index + run < bytes.len() && bytes[index + run] == b'`' {
                    run += 1;
                }
                raw_ticks = run;
                index += run;
                continue;
            }
            b'(' => depth += 1,
            b')' => {
                depth -= 1;
                if depth == 0 {
                    return Some(index);
                }
            }
            _ => {}
        }
        index += 1;
    }
    None
}

/// Wraps illustration calls that stand alone (a line starting with
/// `#identifier(` whose call ends a line) in a ```typst fence, so multi-line
/// figure demos read as code instead of shattered prose.
fn fence_standalone_calls(text: &str) -> String {
    let mut output = String::with_capacity(text.len());
    let mut remaining = text;
    let mut in_fence = false;
    while !remaining.is_empty() {
        let line_end = remaining
            .find('\n')
            .map(|index| index + 1)
            .unwrap_or(remaining.len());
        let line = &remaining[..line_end];
        let trimmed = line.trim_start();
        if trimmed.starts_with("```") {
            in_fence = !in_fence;
            output.push_str(line);
            remaining = &remaining[line_end..];
            continue;
        }
        if !in_fence {
            if let Some(fenced_end) = standalone_call_end(remaining, line, trimmed) {
                let indent = line.len() - trimmed.len();
                output.push_str("```typst\n");
                output.push_str(remaining[indent..fenced_end].trim_end());
                output.push_str("\n```\n");
                remaining = &remaining[fenced_end..];
                if remaining.starts_with('\n') {
                    remaining = &remaining[1..];
                }
                continue;
            }
        }
        output.push_str(line);
        remaining = &remaining[line_end..];
    }
    output
}

/// When `line` (the first line of `remaining`) opens a standalone call, returns
/// the index just past the call's closing paren.
fn standalone_call_end(remaining: &str, line: &str, trimmed: &str) -> Option<usize> {
    let rest = trimmed.strip_prefix('#')?;
    let ident_len = rest
        .char_indices()
        .find_map(|(index, character)| {
            (!(is_typst_identifier_char(character) || character == '.')).then_some(index)
        })
        .unwrap_or(rest.len());
    if ident_len == 0 || !rest[ident_len..].starts_with('(') {
        return None;
    }
    let indent = line.len() - trimmed.len();
    let open = indent + 1 + ident_len;
    let close = matching_paren_end(remaining, open)?;
    let after = &remaining[close + 1..];
    let after_line_end = after.find('\n').unwrap_or(after.len());
    after[..after_line_end]
        .trim()
        .is_empty()
        .then_some(close + 1 + after_line_end)
}

fn let_exports_from_statement(statement: &str, documentation: String) -> Option<Vec<PackageExport>> {
    let start = statement.find("#let")?;
    let mut rest = statement.get(start + "#let".len()..)?.trim_start();
    if rest.starts_with('(') {
        rest = rest.get(1..)?;
        let end = rest.find(')')?;
        let names = rest.get(..end)?;
        let exports = names
            .split(',')
            .filter_map(|item| {
                let name = item.trim();
                is_export_name(name).then(|| PackageExport {
                    name: name.to_string(),
                    kind: "variable".to_string(),
                    documentation: documentation.clone(),
                    signature: None,
                })
            })
            .collect::<Vec<_>>();
        return (!exports.is_empty()).then_some(exports);
    }

    let name_end = rest
        .char_indices()
        .find_map(|(index, character)| (!is_typst_identifier_char(character)).then_some(index))
        .unwrap_or(rest.len());
    let name = rest.get(..name_end)?;
    if !is_export_name(name) {
        return None;
    }
    let after_name = rest.get(name_end..).unwrap_or("").trim_start();
    let signature = function_signature(name, after_name);
    let kind = if signature.is_some() {
        "function"
    } else {
        "variable"
    };

    Some(vec![PackageExport {
        name: name.to_string(),
        kind: kind.to_string(),
        documentation,
        signature,
    }])
}

fn paren_balance(text: &str) -> i32 {
    let mut depth = 0;
    let mut in_string = false;
    let mut in_raw = false;
    let mut escaped = false;
    for character in text.chars() {
        if escaped {
            escaped = false;
            continue;
        }
        if character == '\\' && in_string {
            escaped = true;
            continue;
        }
        if character == '"' && !in_raw {
            in_string = !in_string;
            continue;
        }
        if character == '`' && !in_string {
            in_raw = !in_raw;
            continue;
        }
        if in_string || in_raw {
            continue;
        }
        match character {
            '(' => depth += 1,
            ')' => depth -= 1,
            _ => {}
        }
    }
    depth
}

fn function_signature(name: &str, after_name: &str) -> Option<PackageSignature> {
    let parameters_text = balanced_parenthesized_content(after_name.trim_start())?;
    let parameters = split_top_level_commas(parameters_text)
        .into_iter()
        .filter_map(parameter_label)
        .collect::<Vec<_>>();
    Some(PackageSignature {
        label: format!("{}({})", name, parameters.join(", ")),
        parameters,
    })
}

fn balanced_parenthesized_content(text: &str) -> Option<&str> {
    let text = text.strip_prefix('(')?;
    let mut depth = 1;
    let mut in_string = false;
    let mut in_raw = false;
    let mut escaped = false;
    for (index, character) in text.char_indices() {
        if escaped {
            escaped = false;
            continue;
        }
        if character == '\\' && in_string {
            escaped = true;
            continue;
        }
        if character == '"' && !in_raw {
            in_string = !in_string;
            continue;
        }
        if character == '`' && !in_string {
            in_raw = !in_raw;
            continue;
        }
        if in_string || in_raw {
            continue;
        }
        match character {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if depth == 0 {
                    return text.get(..index);
                }
            }
            _ => {}
        }
    }
    None
}

fn split_top_level_commas(text: &str) -> Vec<&str> {
    let mut parts = Vec::new();
    let mut start = 0;
    let mut paren_depth = 0;
    let mut bracket_depth = 0;
    let mut brace_depth = 0;
    let mut in_string = false;
    let mut in_raw = false;
    let mut escaped = false;
    for (index, character) in text.char_indices() {
        if escaped {
            escaped = false;
            continue;
        }
        if character == '\\' && in_string {
            escaped = true;
            continue;
        }
        if character == '"' && !in_raw {
            in_string = !in_string;
            continue;
        }
        if character == '`' && !in_string {
            in_raw = !in_raw;
            continue;
        }
        if in_string || in_raw {
            continue;
        }
        match character {
            '(' => paren_depth += 1,
            ')' => paren_depth -= 1,
            '[' => bracket_depth += 1,
            ']' => bracket_depth -= 1,
            '{' => brace_depth += 1,
            '}' => brace_depth -= 1,
            ',' if paren_depth == 0 && bracket_depth == 0 && brace_depth == 0 => {
                parts.push(text.get(start..index).unwrap_or("").trim());
                start = index + character.len_utf8();
            }
            _ => {}
        }
    }
    parts.push(text.get(start..).unwrap_or("").trim());
    parts
}

fn parameter_label(parameter: &str) -> Option<String> {
    let parameter = parameter.trim();
    if parameter.is_empty() {
        return None;
    }
    if parameter.starts_with("..") {
        let name = parameter
            .chars()
            .take_while(|character| *character == '.' || is_typst_identifier_char(*character))
            .collect::<String>();
        return (!name.is_empty()).then_some(name);
    }
    let name = parameter
        .split_once(':')
        .map(|(name, _)| name)
        .unwrap_or(parameter)
        .trim();
    is_export_name(name).then(|| name.to_string())
}

fn parse_import_alias(suffix: &str) -> Option<String> {
    let suffix = suffix.trim_start();
    let suffix = suffix.strip_prefix("as")?;
    if suffix
        .chars()
        .next()
        .is_some_and(is_typst_identifier_char)
    {
        return None;
    }
    let suffix = suffix.trim_start();
    let end = suffix
        .char_indices()
        .find_map(|(index, character)| (!is_typst_identifier_char(character)).then_some(index))
        .unwrap_or(suffix.len());
    let alias = suffix.get(..end)?;
    is_export_name(alias).then(|| alias.to_string())
}

fn parse_import_items(list: &str) -> Vec<String> {
    list.split(',')
        .filter_map(|item| {
            let name = item
                .trim()
                .trim_matches(|character: char| character == '(' || character == ')')
                .split('.')
                .next()
                .unwrap_or("")
                .trim();
            (name == "*" || is_export_name(name)).then(|| name.to_string())
        })
        .collect()
}

fn module_name_for_import_path(path: &str) -> String {
    Path::new(path)
        .file_stem()
        .and_then(|name| name.to_str())
        .unwrap_or(path)
        .to_string()
}

fn read_quoted_string(text: &str) -> Option<(&str, &str)> {
    let text = text.trim_start();
    let text = text.strip_prefix('"')?;
    let mut escaped = false;
    for (index, character) in text.char_indices() {
        if escaped {
            escaped = false;
            continue;
        }
        if character == '\\' {
            escaped = true;
            continue;
        }
        if character == '"' {
            let value = text.get(..index)?;
            let suffix = text.get(index + 1..)?;
            return Some((value, suffix));
        }
    }
    None
}

fn strip_line_comment(line: &str) -> &str {
    line.split_once("//")
        .map(|(before, _)| before)
        .unwrap_or(line)
}

fn is_export_name(name: &str) -> bool {
    !name.is_empty()
        && !name.starts_with('_')
        && name.chars().all(is_typst_identifier_char)
        && name
            .chars()
            .next()
            .is_some_and(|character| character.is_ascii_alphabetic() || character == '_')
}

fn is_typst_identifier_char(character: char) -> bool {
    character.is_ascii_alphanumeric() || character == '_' || character == '-'
}

fn workspace_file_paths(root: &str) -> Vec<String> {
    let root = PathBuf::from(root);
    let mut paths = Vec::new();
    collect_workspace_file_paths(&root, &root, &mut paths);
    paths.sort();
    paths
}

fn collect_workspace_file_paths(root: &Path, directory: &Path, paths: &mut Vec<String>) {
    let Ok(entries) = fs::read_dir(directory) else {
        return;
    };

    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            collect_workspace_file_paths(root, &path, paths);
        } else if path.is_file() {
            if let Ok(relative) = path.strip_prefix(root) {
                let package_path = relative
                    .components()
                    .map(|component| component.as_os_str().to_string_lossy())
                    .collect::<Vec<_>>()
                    .join("/");
                if !package_path.is_empty() && !package_path.starts_with('.') {
                    paths.push(package_path);
                }
            }
        }
    }
}

fn completion_replacement_range(text: &str, utf8_offset: usize) -> std::ops::Range<usize> {
    let bytes = text.as_bytes();
    let mut start = utf8_offset;
    while start > 0 && is_word_byte(bytes[start - 1]) {
        start -= 1;
    }
    start..utf8_offset
}

fn clamp_to_char_boundary(text: &str, utf8_offset: usize) -> usize {
    let mut offset = utf8_offset.min(text.len());
    while offset > 0 && !text.is_char_boundary(offset) {
        offset -= 1;
    }
    offset
}

fn hover_for(
    text: &str,
    utf8_offset: usize,
    package_path: &str,
    package_cache_path: &str,
    session_files: &HashMap<String, String>,
    main_path: &str,
    document: Option<&PagedDocument>,
) -> Option<Hover> {
    let (start, end) = hover_symbol_range(text, utf8_offset)?;

    // Keywords parse as keyword tokens rather than identifiers, so resolve
    // them before the identifier-based code-context gate below.
    if let Some(doc) = keyword_construct_at(text, start, true) {
        return Some(Hover {
            start_utf8: start,
            end_utf8: end,
            text: doc.hover_markdown(),
            documentation_url: Some(doc.url.to_string()),
        });
    }

    if !is_hover_code_context(text, start, end) {
        return None;
    }

    let symbol = &text[start..end];
    let mut documentation_url = None;
    let hover_text = if let Some(native) = native_function_help(symbol) {
        documentation_url = official_docs_url(symbol);
        native
    } else if let Some(export) =
        package_export_for_function(text, symbol, package_path, package_cache_path)
    {
        package_export_help(symbol, &export)
    } else if let Some(tooltip) = ide_tooltip_for(session_files, main_path, text, utf8_offset, document) {
        tooltip
    } else {
        format!("Typst symbol `{symbol}`")
    };
    Some(Hover {
        start_utf8: start,
        end_utf8: end,
        text: hover_text,
        documentation_url,
    })
}

fn hover_symbol_range(text: &str, utf8_offset: usize) -> Option<(usize, usize)> {
    let offset = clamp_to_char_boundary(text, utf8_offset);
    let mut start = offset;
    while let Some((index, character)) = text.get(..start)?.char_indices().next_back() {
        if !is_typst_identifier_char(character) {
            break;
        }
        start = index;
    }

    let mut end = offset;
    while let Some(character) = text.get(end..)?.chars().next() {
        if !is_typst_identifier_char(character) {
            break;
        }
        end += character.len_utf8();
    }
    if start == end {
        return None;
    }

    // Include module receivers so `fletcher.diagram` resolves against the
    // imported package rather than looking like an unrelated `diagram` symbol.
    loop {
        let Some(before_dot) = start.checked_sub(1) else {
            break;
        };
        if text.as_bytes().get(before_dot) != Some(&b'.') {
            break;
        }
        let mut receiver_start = before_dot;
        while let Some((index, character)) = text.get(..receiver_start)?.char_indices().next_back() {
            if !is_typst_identifier_char(character) {
                break;
            }
            receiver_start = index;
        }
        if receiver_start == before_dot {
            break;
        }
        start = receiver_start;
    }

    Some((start, end))
}

fn package_export_help(symbol: &str, export: &PackageExport) -> String {
    let display_name = symbol.rsplit_once('.').map_or(symbol, |(_, member)| member);
    let declaration = export
        .signature
        .as_ref()
        .map(|signature| signature.label.as_str())
        .unwrap_or(display_name);
    let mut output = format!("```typst\nlet {declaration};\n```");
    if !export.documentation.trim().is_empty() {
        output.push_str("\n\n");
        output.push_str(export.documentation.trim());
    }
    output
}

fn ide_tooltip_for(
    session_files: &HashMap<String, String>,
    main_path: &str,
    text: &str,
    utf8_offset: usize,
    document: Option<&PagedDocument>,
) -> Option<String> {
    let world = build_completion_world(session_files, main_path, text)?;
    let source = world.source(world.main()).ok()?;
    let cursor = clamp_to_char_boundary(text, utf8_offset);
    let tooltip = tooltip(&world, document, &source, cursor, Side::After)
        .or_else(|| tooltip(&world, document, &source, cursor, Side::Before))?;
    Some(match tooltip {
        IdeTooltip::Text(text) => text.to_string(),
        IdeTooltip::Code(code) => format!("```typst\n{code}\n```"),
    })
}

struct FunctionCallContext {
    function_name: String,
    open_paren: usize,
    active_parameter: usize,
    active_parameter_name: Option<String>,
}

fn signature_help_for(
    text: &str,
    utf8_offset: usize,
    package_path: &str,
    package_cache_path: &str,
) -> Option<SignatureHelp> {
    let Some(context) = function_call_context(text, clamp_to_char_boundary(text, utf8_offset)) else {
        lsp_debug("signature branch=no function call context");
        return keyword_signature_help(text, utf8_offset);
    };
    lsp_debug(format!(
        "signature function='{}' active_parameter={}",
        context.function_name, context.active_parameter
    ));
    if let Some(signature) = native_function_signature(&context.function_name) {
        let active_parameter = active_parameter_index(&signature, &context);
        return Some(SignatureHelp {
            signatures: vec![signature],
            active_signature: 0,
            active_parameter,
            documentation_url: official_docs_url(&context.function_name),
            call_start: Some(context.open_paren),
        });
    }

    let export = package_export_for_function(
        text,
        &context.function_name,
        package_path,
        package_cache_path,
    )?;
    let Some(signature) = export.signature else {
        lsp_debug(format!(
            "signature export '{}' had no inferred signature",
            export.name
        ));
        return None;
    };
    let signature = SignatureInformation {
        label: signature.label,
        documentation: export.documentation,
        parameters: signature
            .parameters
            .into_iter()
            .map(|label| ParameterInformation {
                label,
                documentation: String::new(),
            })
            .collect(),
    };
    let active_parameter = active_parameter_index(&signature, &context);
    Some(SignatureHelp {
        signatures: vec![signature],
        active_signature: 0,
        active_parameter,
        documentation_url: None,
        call_start: Some(context.open_paren),
    })
}

fn active_parameter_index(
    signature: &SignatureInformation,
    context: &FunctionCallContext,
) -> usize {
    if let Some(name) = &context.active_parameter_name
        && let Some(index) = signature
            .parameters
            .iter()
            .position(|parameter| parameter.label.trim_end_matches(':') == name)
    {
        return index;
    }

    context
        .active_parameter
        .min(signature.parameters.len().saturating_sub(1))
}

fn function_call_context(text: &str, utf8_offset: usize) -> Option<FunctionCallContext> {
    let prefix = text.get(..utf8_offset)?;
    let mut stack = Vec::<(usize, usize, usize)>::new();
    let mut in_string = false;
    let mut in_raw = false;
    let mut escaped = false;

    for (index, character) in prefix.char_indices() {
        if escaped {
            escaped = false;
            continue;
        }
        if character == '\\' && in_string {
            escaped = true;
            continue;
        }
        if character == '"' && !in_raw {
            in_string = !in_string;
            continue;
        }
        if character == '`' && !in_string {
            in_raw = !in_raw;
            continue;
        }
        if in_string || in_raw {
            continue;
        }
        match character {
            '(' => stack.push((index, 0, index + 1)),
            ')' => {
                stack.pop();
            }
            ',' => {
                if let Some((_, active_parameter, argument_start)) = stack.last_mut() {
                    *active_parameter += 1;
                    *argument_start = index + 1;
                }
            }
            _ => {}
        }
    }

    let (open_paren, active_parameter, argument_start) = stack.last().copied()?;
    let function_name = function_name_before_open_paren(text, open_paren)?;
    let active_parameter_name = named_argument_name(text.get(argument_start..utf8_offset)?);
    Some(FunctionCallContext {
        function_name,
        open_paren,
        active_parameter,
        active_parameter_name,
    })
}

fn named_argument_name(argument: &str) -> Option<String> {
    let argument = argument.trim_start();
    let end = argument
        .char_indices()
        .find_map(|(index, character)| (!is_typst_identifier_char(character)).then_some(index))
        .unwrap_or(argument.len());
    let name = argument.get(..end)?;
    let rest = argument.get(end..)?.trim_start();
    (!name.is_empty() && rest.starts_with(':')).then(|| name.to_string())
}

#[derive(Clone)]
struct NativeParameterMetadata {
    name: String,
    type_label: String,
    hover_type_label: String,
    documentation: String,
    default: Option<String>,
    positional: bool,
    named: bool,
    variadic: bool,
    required: bool,
    settable: bool,
}

fn native_function(name: &str) -> Option<Func> {
    let name = name.strip_prefix("std.").unwrap_or(name);
    let Value::Func(func) = shared_completion_library().global.scope().get(name)?.read() else {
        return None;
    };
    Some(func.clone())
}

fn native_function_parameters(name: &str, func: &Func) -> Vec<NativeParameterMetadata> {
    let mut positional = Vec::new();
    let mut named = Vec::new();
    let mut variadic = Vec::new();

    for parameter in func.params() {
        let Some(parameter_name) = parameter.name() else {
            continue;
        };
        let (type_label, hover_type_label) = match &parameter {
            ParamInfo::Native(info) => {
                native_parameter_type_labels(name, parameter_name, &info.input)
            }
            _ => ("any".to_string(), "any".to_string()),
        };
        let documentation = parameter
            .to_native()
            .map(|info| typst_docs_to_markdown(info.docs))
            .unwrap_or_default();
        let metadata = NativeParameterMetadata {
            name: parameter_name.to_string(),
            type_label,
            hover_type_label,
            documentation,
            default: parameter.default().map(|value| value.repr().to_string()),
            positional: parameter.positional(),
            named: parameter.named(),
            variadic: parameter.variadic(),
            required: parameter.required(),
            settable: parameter.settable(),
        };

        if metadata.variadic {
            variadic.push(metadata);
        } else if metadata.positional {
            positional.push(metadata);
        } else if metadata.named {
            named.push(metadata);
        }
    }

    named.sort_by(|left, right| left.name.cmp(&right.name));
    positional.extend(named);
    positional.extend(variadic);
    positional
}

fn native_function_signature(name: &str) -> Option<SignatureInformation> {
    let func = native_function(name)?;
    let display_name = func.name().unwrap_or(name.strip_prefix("std.").unwrap_or(name));
    let parameters = native_function_parameters(display_name, &func);
    let mut label = format!("{display_name}(");
    for (index, parameter) in parameters.iter().enumerate() {
        if index > 0 {
            label.push_str(", ");
        }
        if parameter.variadic {
            label.push_str("..");
        }
        label.push_str(&parameter.name);
        label.push_str(": ");
        label.push_str(&parameter.type_label);
    }
    label.push(')');
    label.push_str(" -> ");
    label.push_str(&native_function_return_type(display_name, &func));

    Some(SignatureInformation {
        label,
        documentation: typst_docs_to_markdown(func.docs().unwrap_or_default()),
        parameters: parameters
            .into_iter()
            .map(|parameter| ParameterInformation {
                label: parameter.name,
                documentation: parameter.documentation,
            })
            .collect(),
    })
}

/// The typst.app reference URL for a standard-library symbol. Scoped names
/// (`image.decode`, `calc.pow`) link to their parent's page. Package symbols
/// and unknown names get no link.
fn official_docs_url(name: &str) -> Option<String> {
    let base = name.strip_prefix("std.").unwrap_or(name);
    if let Some(category) = official_docs_category(base) {
        return Some(format!("https://typst.app/docs/reference/{category}/{base}/"));
    }
    let (parent, _) = base.split_once('.')?;
    let category = official_docs_category(parent)?;
    Some(format!("https://typst.app/docs/reference/{category}/{parent}/"))
}

fn official_docs_category(name: &str) -> Option<&'static str> {
    Some(match name {
        "bibliography" | "cite" | "document" | "emph" | "enum" | "figure" | "footnote"
        | "heading" | "link" | "list" | "numbering" | "outline" | "par" | "parbreak"
        | "quote" | "ref" | "strong" | "table" | "terms" => "model",
        "align" | "block" | "box" | "colbreak" | "columns" | "grid" | "h" | "hide"
        | "layout" | "measure" | "move" | "pad" | "page" | "pagebreak" | "place"
        | "repeat" | "rotate" | "scale" | "skew" | "stack" | "v" => "layout",
        "highlight" | "linebreak" | "lorem" | "lower" | "overline" | "raw" | "smallcaps"
        | "smartquote" | "strike" | "sub" | "super" | "text" | "underline" | "upper" => "text",
        "circle" | "color" | "curve" | "ellipse" | "gradient" | "image" | "line" | "path"
        | "pattern" | "polygon" | "rect" | "square" | "stroke" | "tiling" => "visualize",
        "arguments" | "array" | "assert" | "bool" | "bytes" | "calc" | "content"
        | "datetime" | "decimal" | "dictionary" | "duration" | "eval" | "float"
        | "function" | "int" | "label" | "module" | "panic" | "plugin" | "regex" | "repr"
        | "selector" | "str" | "symbol" | "sys" | "type" | "version" => "foundations",
        "counter" | "here" | "locate" | "metadata" | "query" | "state" => "introspection",
        "cbor" | "csv" | "json" | "read" | "toml" | "xml" | "yaml" => "data-loading",
        _ => return None,
    })
}

/// Documentation for language keywords (`#import`, `#set`, ...). Keywords have
/// no entry in the standard library scope and parse as keyword tokens rather
/// than identifiers, so hover and signature help resolve them through the
/// syntax tree instead of the function tables.
struct KeywordDoc {
    forms: &'static [&'static str],
    summary: &'static str,
    url: &'static str,
}

impl KeywordDoc {
    fn hover_markdown(&self) -> String {
        format!("```typst\n{}\n```\n\n{}", self.forms.join("\n"), self.summary)
    }
}

const SCRIPTING_DOCS: &str = "https://typst.app/docs/reference/scripting/";
const STYLING_DOCS: &str = "https://typst.app/docs/reference/styling/";

/// Maps a keyword construct's syntax kind to its documentation. Keyed on the
/// construct (`ModuleImport`), not the token (`Import`), so related tokens
/// like `as`, `in`, and `else` resolve to the construct that owns them.
fn construct_keyword_doc(kind: SyntaxKind) -> Option<&'static KeywordDoc> {
    Some(match kind {
        SyntaxKind::ModuleImport => &KeywordDoc {
            forms: &[
                "#import \"utils.typ\"",
                "#import \"utils.typ\": rect, item",
                "#import \"@preview/example:0.1.0\": *",
                "#import \"utils.typ\" as u",
            ],
            summary: "Imports definitions from another file, an installed package, or a \
                module value. A plain import binds the module itself; `:` imports specific \
                items (`*` for everything); `as` renames the binding.",
            url: "https://typst.app/docs/reference/scripting/#modules",
        },
        SyntaxKind::ModuleInclude => &KeywordDoc {
            forms: &["#include \"chapter.typ\""],
            summary: "Evaluates another file and includes its content in the document. Use \
                `import` instead to access a file's definitions without inserting its \
                content.",
            url: "https://typst.app/docs/reference/scripting/#modules",
        },
        SyntaxKind::LetBinding => &KeywordDoc {
            forms: &[
                "#let name = value",
                "#let double(x) = 2 * x",
                "#let (first, second) = pair",
            ],
            summary: "Binds a name to a value. With a parameter list it defines a function; \
                with a pattern it destructures arrays and dictionaries.",
            url: "https://typst.app/docs/reference/scripting/#bindings-and-destructuring",
        },
        SyntaxKind::SetRule => &KeywordDoc {
            forms: &[
                "#set text(size: 11pt)",
                "#set par(justify: true) if condition",
            ],
            summary: "Configures default arguments for an element function from here to the \
                end of the enclosing scope. A trailing `if` applies the rule conditionally.",
            url: "https://typst.app/docs/reference/styling/#set-rules",
        },
        SyntaxKind::ShowRule => &KeywordDoc {
            forms: &[
                "#show heading: it => block(it.body)",
                "#show \"Text\": smallcaps",
                "#show emph: set text(blue)",
                "#show: template",
            ],
            summary: "Transforms every element matching the selector with a function, \
                replacement content, or a set rule. Without a selector (`#show: rule`) it \
                applies to the rest of the document — commonly used to apply templates.",
            url: "https://typst.app/docs/reference/styling/#show-rules",
        },
        SyntaxKind::Conditional => &KeywordDoc {
            forms: &[
                "#if condition [..] else [..]",
                "#if a {..} else if b {..}",
            ],
            summary: "Evaluates one branch depending on a condition. Branches are content \
                blocks `[..]` or code blocks `{..}`; `else` and `else if` are optional. The \
                conditional is an expression that yields the taken branch's value.",
            url: "https://typst.app/docs/reference/scripting/#conditionals",
        },
        SyntaxKind::ForLoop => &KeywordDoc {
            forms: &[
                "#for value in iterable [..]",
                "#for (key, value) in dictionary [..]",
            ],
            summary: "Repeats its body for each item of an array, dictionary, string, or \
                range. Patterns destructure items; `break` and `continue` control the \
                iteration.",
            url: "https://typst.app/docs/reference/scripting/#loops",
        },
        SyntaxKind::WhileLoop => &KeywordDoc {
            forms: &["#while condition [..]"],
            summary: "Repeats its body as long as the condition stays true.",
            url: "https://typst.app/docs/reference/scripting/#loops",
        },
        SyntaxKind::LoopBreak => &KeywordDoc {
            forms: &["#break"],
            summary: "Exits the enclosing loop immediately.",
            url: "https://typst.app/docs/reference/scripting/#loops",
        },
        SyntaxKind::LoopContinue => &KeywordDoc {
            forms: &["#continue"],
            summary: "Skips to the enclosing loop's next iteration.",
            url: "https://typst.app/docs/reference/scripting/#loops",
        },
        SyntaxKind::FuncReturn => &KeywordDoc {
            forms: &["#let f(x) = { return value }"],
            summary: "Exits the enclosing function early, optionally with a value. Without \
                `return`, a function yields the joined value of its body.",
            url: "https://typst.app/docs/reference/scripting/#bindings-and-destructuring",
        },
        SyntaxKind::Contextual => &KeywordDoc {
            forms: &["#context text.size", "#context { .. }"],
            summary: "Provides access to contextual data — the current location in the \
                document and the active style settings. Required to read properties like \
                `text.size` or display counters and state.",
            url: "https://typst.app/docs/reference/context/",
        },
        _ => return None,
    })
}

/// Keyword tokens that may start or appear inside a documented construct.
fn is_statement_keyword(kind: SyntaxKind) -> bool {
    matches!(
        kind,
        SyntaxKind::Import
            | SyntaxKind::Include
            | SyntaxKind::Let
            | SyntaxKind::Set
            | SyntaxKind::Show
            | SyntaxKind::If
            | SyntaxKind::Else
            | SyntaxKind::For
            | SyntaxKind::While
            | SyntaxKind::Break
            | SyntaxKind::Continue
            | SyntaxKind::Return
            | SyntaxKind::Context
            | SyntaxKind::As
            | SyntaxKind::In
    )
}

/// Finds the keyword construct governing `utf8_offset`. With
/// `require_keyword_token` (hover), the leaf itself must be a keyword token;
/// without it (signature help), any position inside the construct's header
/// counts, but content/code bodies are excluded so the panel doesn't linger
/// while writing `[..]` or `{..}` bodies.
fn keyword_construct_at(
    text: &str,
    utf8_offset: usize,
    require_keyword_token: bool,
) -> Option<&'static KeywordDoc> {
    let root = parse(text);
    let cursor = clamp_to_char_boundary(text, utf8_offset);
    let linked = LinkedNode::new(&root);
    for side in [Side::Before, Side::After] {
        let Some(mut leaf) = linked.leaf_at(cursor, side) else {
            continue;
        };
        // A caret after trailing whitespace (`#import "utils.typ": |`) lands
        // on a space token that is a sibling of the construct; hop to the
        // previous leaf as long as the caret stays on the same line.
        if !require_keyword_token
            && leaf.kind() == SyntaxKind::Space
            && !text[leaf.offset()..cursor].contains('\n')
            && let Some(previous) = leaf.prev_leaf()
        {
            leaf = previous;
        }
        if require_keyword_token && !is_statement_keyword(leaf.kind()) {
            continue;
        }
        let mut node = Some(leaf);
        while let Some(current) = node {
            if !require_keyword_token
                && matches!(current.kind(), SyntaxKind::ContentBlock | SyntaxKind::CodeBlock)
            {
                break;
            }
            if let Some(doc) = construct_keyword_doc(current.kind()) {
                return Some(doc);
            }
            node = current.parent().cloned();
        }
    }
    None
}

fn keyword_signature_help(text: &str, utf8_offset: usize) -> Option<SignatureHelp> {
    let doc = keyword_construct_at(text, utf8_offset, false)?;
    lsp_debug(format!(
        "signature branch=keyword '{}'",
        doc.forms.first().copied().unwrap_or_default()
    ));
    Some(SignatureHelp {
        signatures: vec![SignatureInformation {
            label: doc.forms.join("\n"),
            documentation: doc.summary.to_string(),
            parameters: Vec::new(),
        }],
        active_signature: 0,
        active_parameter: 0,
        documentation_url: Some(doc.url.to_string()),
        call_start: None,
    })
}

fn native_function_help(name: &str) -> Option<String> {
    let func = native_function(name)?;
    let display_name = func.name().unwrap_or(name.strip_prefix("std.").unwrap_or(name));
    let parameters = native_function_parameters(display_name, &func);
    // The `typst-signature` fence keeps the summary machine-readable so the
    // UI can render type unions as colored pills; an `element` info token
    // marks element functions (usable in set/show rules).
    let mut output = String::from("```typst-signature");
    if func.to_element().is_some() {
        output.push_str(" element");
    }
    output.push('\n');
    output.push_str(display_name);
    output.push_str("(\n");
    for parameter in &parameters {
        output.push_str("  ");
        if parameter.variadic {
            output.push_str("..");
        }
        output.push_str(&parameter.name);
        output.push_str(": ");
        output.push_str(&parameter.hover_type_label);
        if let Some(default) = &parameter.default {
            output.push_str(" = ");
            output.push_str(default);
        }
        output.push_str(",\n");
    }
    output.push_str(") -> ");
    output.push_str(&native_function_return_type(display_name, &func));
    output.push_str("\n```\n\n");
    output.push_str(&typst_docs_to_markdown(func.docs().unwrap_or_default()));

    let positional = parameters
        .iter()
        .filter(|parameter| parameter.positional && !parameter.variadic)
        .collect::<Vec<_>>();
    let named = parameters
        .iter()
        .filter(|parameter| parameter.named && !parameter.positional && !parameter.variadic)
        .collect::<Vec<_>>();
    let variadic = parameters
        .iter()
        .filter(|parameter| parameter.variadic)
        .collect::<Vec<_>>();
    append_parameter_help(&mut output, "Positional Parameters", &positional);
    append_parameter_help(&mut output, "Named Parameters", &named);
    append_parameter_help(&mut output, "Rest Parameters", &variadic);
    Some(output)
}

fn append_parameter_help(
    output: &mut String,
    heading: &str,
    parameters: &[&NativeParameterMetadata],
) {
    if parameters.is_empty() {
        return;
    }
    output.push_str("\n\n# ");
    output.push_str(heading);
    for parameter in parameters {
        output.push_str("\n\n## ");
        output.push_str(&parameter.name);
        output.push_str("\n\n```typst\ntype: ");
        output.push_str(&parameter.type_label);
        let flags = parameter_flags(parameter);
        if !flags.is_empty() {
            output.push_str("\nflags: ");
            output.push_str(&flags.join(" "));
        }
        if let Some(default) = &parameter.default {
            output.push_str("\ndefault: ");
            output.push_str(default);
        }
        output.push_str("\n```\n\n");
        output.push_str(parameter.documentation.trim());
    }
}

/// The specification chips shown after a parameter's name, mirroring the
/// official documentation ("Required", "Positional", "Settable", ...).
fn parameter_flags(parameter: &NativeParameterMetadata) -> Vec<&'static str> {
    let mut flags = Vec::new();
    if parameter.required {
        flags.push("required");
    }
    if parameter.positional {
        flags.push("positional");
    }
    if parameter.named && !parameter.positional {
        flags.push("named");
    }
    if parameter.variadic {
        flags.push("variadic");
    }
    if parameter.settable {
        flags.push("settable");
    }
    flags
}

fn native_function_return_type(name: &str, func: &Func) -> String {
    if func.to_element().is_some() {
        return name.to_string();
    }
    func.returns().map(cast_info_label).unwrap_or_else(|| "any".to_string())
}

fn native_parameter_type_labels(
    function_name: &str,
    parameter_name: &str,
    input: &CastInfo,
) -> (String, String) {
    if function_name == "image" {
        let labels = match parameter_name {
            "source" => ("image", "image"),
            "alt" => ("none | str", "none | str"),
            "fit" => ("\"contain\" | \"cover\" | \"stretch\"", "str"),
            "format" => (
                "\"gif\" | \"jpg\" | \"pdf\" | \"png\" | \"svg\" | \"webp\" | auto | dictionary",
                "auto | dictionary | str",
            ),
            "height" => ("auto | fraction | relative", "auto | fraction | relative"),
            "icc" => ("auto | bytes | str", "auto | bytes | str"),
            "page" => ("int", "int"),
            "scaling" => ("\"pixelated\" | \"smooth\" | auto", "auto | str"),
            "width" => ("auto | relative", "auto | relative"),
            _ => {
                let label = cast_info_label(input);
                return (label.clone(), label);
            }
        };
        return (labels.0.to_string(), labels.1.to_string());
    }

    let label = cast_info_label(input);
    (label.clone(), label)
}

fn cast_info_label(info: &CastInfo) -> String {
    let mut labels = Vec::new();
    info.walk(|item| {
        let label = match item {
            CastInfo::Any => "any".to_string(),
            CastInfo::Value(value, _) => value.repr().to_string(),
            CastInfo::Type(ty) => match ty.to_string().as_str() {
                "integer" => "int".to_string(),
                "string" | "path" => "str".to_string(),
                "relative length" => "relative".to_string(),
                other => other.to_string(),
            },
            CastInfo::Union(_) => return,
        };
        if !labels.contains(&label) {
            labels.push(label);
        }
    });
    if labels.is_empty() {
        "any".to_string()
    } else {
        labels.join(" | ")
    }
}

fn typst_docs_to_markdown(docs: &str) -> String {
    // Typst 0.15's stdlib docs use the same doc-site markup as packages
    // (`#example(..)`, `#short-or-long[..][..]`, standalone illustration
    // calls); rewrite all of it before line processing.
    let docs = format_doc_site_markup(docs);
    let docs = docs.replace("```example", "```typst");
    let mut output = String::new();
    for (index, line) in docs.lines().enumerate() {
        if index > 0 {
            output.push('\n');
        }
        if let Some(heading) = line.strip_prefix("= ") {
            output.push_str("## ");
            output.push_str(heading.split(" <").next().unwrap_or(heading));
        } else {
            output.push_str(&replace_typst_doc_references(line));
        }
    }
    output.replace("`{", "`").replace("}`", "`")
}

fn replace_typst_doc_references(line: &str) -> String {
    let mut output = String::new();
    let mut rest = line;
    while let Some(at) = rest.find('@') {
        output.push_str(&rest[..at]);
        let after = &rest[at + 1..];
        let reference_len = after
            .char_indices()
            .find_map(|(index, character)| {
                (!(character.is_ascii_alphanumeric()
                    || matches!(character, '-' | '_' | '.' | ':')))
                    .then_some(index)
            })
            .unwrap_or(after.len());
        if reference_len == 0 {
            output.push('@');
            rest = after;
            continue;
        }
        let raw_reference = &after[..reference_len];
        let has_trailing_period = raw_reference.ends_with('.');
        let reference = raw_reference.trim_end_matches('.');
        let following = &after[reference_len..];
        let url = official_docs_url(reference);
        if let Some(content) = following.strip_prefix('[')
            && let Some(close) = content.find(']')
        {
            push_doc_reference(&mut output, &content[..close], url.as_deref());
            rest = &content[close + 1..];
        } else {
            let display = reference
                .rsplit(['.', ':'])
                .next()
                .unwrap_or(reference);
            match url.as_deref() {
                Some(url) => push_doc_reference(&mut output, display, Some(url)),
                None => {
                    output.push('[');
                    output.push_str(display);
                    output.push(']');
                }
            }
            rest = following;
        }
        if has_trailing_period {
            output.push('.');
        }
    }
    output.push_str(rest);
    output
}

/// Writes a doc reference as a markdown link to its official page when one is
/// known, or as plain display text otherwise.
fn push_doc_reference(output: &mut String, display: &str, url: Option<&str>) {
    match url {
        Some(url) => {
            output.push('[');
            output.push_str(display);
            output.push_str("](");
            output.push_str(url);
            output.push(')');
        }
        None => output.push_str(display),
    }
}

fn function_name_before_open_paren(text: &str, open_paren: usize) -> Option<String> {
    let before = text.get(..open_paren)?.trim_end();
    let start = before
        .char_indices()
        .rev()
        .find_map(|(index, character)| {
            (!(is_typst_identifier_char(character) || character == '.'))
                .then_some(index + character.len_utf8())
        })
        .unwrap_or(0);
    let name = before.get(start..)?.trim();
    (!name.is_empty()).then(|| name.to_string())
}

fn package_export_for_function(
    text: &str,
    function_name: &str,
    package_path: &str,
    package_cache_path: &str,
) -> Option<PackageExport> {
    let (receiver, member) = function_name
        .rsplit_once('.')
        .map(|(receiver, member)| (Some(receiver), member))
        .unwrap_or((None, function_name));
    let imports = package_imports_in_text(text);
    lsp_debug(format!(
        "signature package lookup function='{function_name}' receiver={receiver:?} member='{member}' imports={}",
        imports.len()
    ));

    for import in imports {
        let Some(package_root) = package_root_for_spec(&import.spec, package_path, package_cache_path)
        else {
            lsp_debug(format!(
                "signature root missing spec={} local='{}' cache='{}'",
                import.spec.label(),
                package_path,
                package_cache_path
            ));
            continue;
        };
        let exports = package_exports(&package_root);
        lsp_debug(format!(
            "signature inspect spec={} exports={} module={:?} wildcard={} items={:?}",
            import.spec.label(),
            exports.len(),
            import.module_name,
            import.wildcard,
            import.items
        ));

        if let Some(receiver) = receiver {
            if import.module_name.as_deref() == Some(receiver) {
                if let Some(export) = exports.get(member) {
                    return Some(export.clone());
                }
            }
            continue;
        }

        if import.wildcard || import.items.iter().any(|item| item == member) {
            if let Some(export) = exports.get(member) {
                return Some(export.clone());
            }
        }
    }
    lsp_debug(format!(
        "signature package lookup missed function='{function_name}'"
    ));
    None
}

fn is_hover_code_context(text: &str, start: usize, end: usize) -> bool {
    let root = parse(text);
    syntax_range_contains_identifier(&root, 0, start, end)
}

fn syntax_range_contains_identifier(
    node: &SyntaxNode,
    node_start: usize,
    range_start: usize,
    range_end: usize,
) -> bool {
    let node_end = node_start + node.len();
    if node_end <= range_start || node_start >= range_end {
        return false;
    }
    if matches!(node.kind(), SyntaxKind::Ident | SyntaxKind::MathIdent) {
        return true;
    }

    let mut child_start = node_start;
    for child in node.children() {
        if syntax_range_contains_identifier(&child, child_start, range_start, range_end) {
            return true;
        }
        child_start += child.len();
    }
    false
}

/// See `typeset_typst_insertion_context`. Follows the syntax tree down to the
/// innermost node around the offset, switching as it enters each kind.
fn insertion_context_for(text: &str, offset: usize) -> &'static str {
    let root = parse(text);
    let mut context = "content";
    let mut node = &root;
    let mut node_start = 0;
    'descend: loop {
        let mut start = node_start;
        let mut after_hash = false;
        for child in node.children() {
            let end = start + child.len();
            // Nothing after these closes them, so their end is still inside.
            // The parser leaves the spaces after an unclosed equation out of it.
            let is_open_ended = match child.kind() {
                SyntaxKind::LineComment => offset == end,
                SyntaxKind::Equation => {
                    let is_closed = child.children().len() > 1
                        && child.children().last().is_some_and(|last| last.kind() == SyntaxKind::Dollar);
                    !is_closed
                        && offset >= end
                        && text.get(end..offset).is_some_and(|gap| gap.trim().is_empty())
                }
                _ => false,
            };
            if start < offset && (offset < end || is_open_ended) {
                match child.kind() {
                    SyntaxKind::Equation => context = "math",
                    SyntaxKind::Str
                    | SyntaxKind::Raw
                    | SyntaxKind::LineComment
                    | SyntaxKind::BlockComment => return "literal",
                    SyntaxKind::ContentBlock | SyntaxKind::CodeBlock => context = "content",
                    // `#` in math escapes to code for the expression after it.
                    _ if after_hash => context = "content",
                    _ => {}
                }
                node = child;
                node_start = start;
                continue 'descend;
            }
            after_hash = child.kind() == SyntaxKind::Hash;
            start = end;
        }
        return context;
    }
}

/// An expression inside an equation; see `typeset_typst_math_expression`.
#[derive(Serialize, Debug, PartialEq)]
struct MathExpression {
    start_utf8: usize,
    end_utf8: usize,
    /// Whether it is part of a fraction, script or root, so that anything
    /// longer put in its place needs parentheses around it.
    is_operand: bool,
    /// The definitions and imports before it, which it may use.
    preamble: String,
}

fn math_expression_for(text: &str, start: usize, end: usize) -> Option<MathExpression> {
    let start = clamp_to_char_boundary(text, start);
    let end = clamp_to_char_boundary(text, end).max(start);
    let selected = &text[start..end];
    let start = start + (selected.len() - selected.trim_start().len());
    let end = start + selected.trim().len();
    if start == end {
        return None;
    }

    let root = parse(text);
    // The innermost equation around the selection.
    let (mut node, mut offset) = (&root, 0);
    let mut equation = None;
    'descend: loop {
        let mut child_start = offset;
        for child in node.children() {
            if child_start <= start && end <= child_start + child.len() {
                (node, offset) = (child, child_start);
                if node.kind() == SyntaxKind::Equation {
                    equation = Some((node, offset));
                }
                continue 'descend;
            }
            child_start += child.len();
        }
        break;
    }
    let (equation, equation_start) = equation?;

    let mut child_start = equation_start;
    let mut body = None;
    for child in equation.children() {
        if child.kind() == SyntaxKind::Math {
            body = Some((child, child_start));
        }
        child_start += child.len();
    }
    let (body, body_start) = body?;
    let inside = body_start <= start && end <= body_start + body.len();
    let (range, is_operand) = if inside {
        enclosing_math(body, body_start, start, end, false)?
    } else {
        // A dollar sign was selected, too: all of it.
        (math_run(body, body_start, body_start, body_start + body.len())?, false)
    };
    Some(MathExpression {
        start_utf8: range.start,
        end_utf8: range.end,
        is_operand,
        preamble: math_preamble(text, &root, equation_start),
    })
}

/// The smallest part of `node` around the selection that stands by itself,
/// and whether it is an operand.
fn enclosing_math(
    node: &SyntaxNode,
    offset: usize,
    start: usize,
    end: usize,
    is_operand: bool,
) -> Option<(std::ops::Range<usize>, bool)> {
    let kind = node.kind();
    let operands = matches!(kind, SyntaxKind::MathAttach | SyntaxKind::MathFrac | SyntaxKind::MathRoot);
    let mut child_start = offset;
    let mut after_hash = false;
    for (index, child) in node.children().enumerate() {
        let is_name = (kind == SyntaxKind::FuncCall && index == 0) || kind == SyntaxKind::FieldAccess;
        // `#` in math escapes to code, which goes with its `#` or not at all.
        if child_start <= start && end <= child_start + child.len() && !is_name && !after_hash
            && let Some(found) = enclosing_math(child, child_start, start, end, operands)
        {
            return Some(found);
        }
        after_hash = child.kind() == SyntaxKind::Hash;
        child_start += child.len();
    }
    match kind {
        SyntaxKind::Math => math_run(node, offset, start, end).map(|range| (range, is_operand)),
        SyntaxKind::MathAttach
        | SyntaxKind::MathFrac
        | SyntaxKind::MathRoot
        | SyntaxKind::MathDelimited
        | SyntaxKind::MathText
        | SyntaxKind::MathIdent
        | SyntaxKind::MathShorthand
        | SyntaxKind::FuncCall
        | SyntaxKind::FieldAccess
        | SyntaxKind::Escape
        | SyntaxKind::Str => Some((offset..offset + node.len(), is_operand)),
        _ => None,
    }
}

/// The parts of a sequence that the selection touches, without the spaces
/// around them.
fn math_run(node: &SyntaxNode, offset: usize, start: usize, end: usize) -> Option<std::ops::Range<usize>> {
    let mut run: Option<std::ops::Range<usize>> = None;
    let mut child_start = offset;
    let mut hash_start = None;
    for child in node.children() {
        let child_end = child_start + child.len();
        let is_hash = child.kind() == SyntaxKind::Hash;
        if start < child_end && child_start < end && !child.kind().is_trivia() {
            let from = hash_start.unwrap_or(child_start);
            run = Some(run.map_or(from, |run| run.start)..child_end);
        } else if let (Some(hash), Some(run)) = (hash_start, run.as_mut())
            && run.end == child_start
            && start <= hash
        {
            // The selection ended on the `#`.
            run.end = child_end;
        }
        hash_start = is_hash.then_some(child_start);
        child_start = child_end;
    }
    run
}

/// The document's own definitions, imports and settings for math before
/// `offset`, one to a line.
fn math_preamble(text: &str, root: &SyntaxNode, offset: usize) -> String {
    let mut preamble = String::new();
    let mut child_start = 0;
    for child in root.children() {
        let child_end = child_start + child.len();
        if child_end > offset {
            break;
        }
        let text = &text[child_start..child_end];
        let is_wanted = match child.kind() {
            SyntaxKind::LetBinding | SyntaxKind::ModuleImport => true,
            SyntaxKind::SetRule => text.trim_start_matches("set").trim_start().starts_with("math."),
            _ => false,
        };
        if is_wanted {
            preamble.push('#');
            preamble.push_str(text);
            preamble.push('\n');
        }
        child_start = child_end;
    }
    preamble
}

fn prose_ranges_for(text: &str, ignore_commands: bool) -> Vec<ProseRange> {
    let root = parse(text);
    let mut syntax_ranges = Vec::new();
    collect_prose_ranges(&root, 0, ignore_commands, &mut syntax_ranges);
    let mut quoted_ranges = Vec::new();
    collect_quoted_non_prose(text, &mut quoted_ranges);

    let mut merged: Vec<std::ops::Range<usize>> = Vec::new();
    for range in syntax_ranges {
        if let Some(previous) = merged.last_mut()
            && range.start <= previous.end
        {
            previous.end = previous.end.max(range.end);
        } else {
            merged.push(range);
        }
    }

    let mut prose_ranges = Vec::new();
    for range in merged {
        let mut cursor = range.start;
        for quoted in &quoted_ranges {
            if quoted.end <= cursor || quoted.start >= range.end {
                continue;
            }
            if cursor < quoted.start {
                prose_ranges.push(cursor..quoted.start.min(range.end));
            }
            cursor = cursor.max(quoted.end);
            if cursor >= range.end {
                break;
            }
        }
        if cursor < range.end {
            prose_ranges.push(cursor..range.end);
        }
    }

    prose_ranges
        .into_iter()
        .map(|range| ProseRange {
            start_utf8: range.start,
            end_utf8: range.end,
        })
        .collect()
}

fn collect_quoted_non_prose(text: &str, ranges: &mut Vec<std::ops::Range<usize>>) {
    let bytes = text.as_bytes();
    let mut index = 0;
    let mut double_quote_start: Option<usize> = None;
    let mut backtick_start: Option<usize> = None;

    while index < bytes.len() {
        match bytes[index] {
            b'"' if backtick_start.is_none() && !is_escaped_quote(bytes, index) => {
                if let Some(start) = double_quote_start.take() {
                    ranges.push(start..index + 1);
                } else {
                    double_quote_start = Some(index);
                }
            }
            b'`' if double_quote_start.is_none() => {
                if let Some(start) = backtick_start.take() {
                    ranges.push(start..index + 1);
                } else {
                    backtick_start = Some(index);
                }
            }
            _ => {}
        }
        index += 1;
    }

    if let Some(start) = double_quote_start {
        ranges.push(start..bytes.len());
    }
    if let Some(start) = backtick_start {
        ranges.push(start..bytes.len());
    }
}

fn is_escaped_quote(bytes: &[u8], quote_index: usize) -> bool {
    let mut slash_count = 0;
    let mut index = quote_index;
    while index > 0 {
        index -= 1;
        if bytes[index] == b'\\' {
            slash_count += 1;
        } else {
            break;
        }
    }
    slash_count % 2 == 1
}

/// Collects the natural-language leaves that the semantic-token pass
/// treats as markup text. Strings, raw blocks, math, comments, identifiers, and
/// other code leaves are excluded by construction rather than spell-checking
/// the complement of a few known code nodes.
fn collect_prose_ranges(
    node: &SyntaxNode,
    offset: usize,
    ignore_commands: bool,
    ranges: &mut Vec<std::ops::Range<usize>>,
) {
    match node.kind() {
        SyntaxKind::Code
        | SyntaxKind::CodeBlock
        | SyntaxKind::Math
        | SyntaxKind::Raw
        | SyntaxKind::LineComment
        | SyntaxKind::BlockComment
        | SyntaxKind::ModuleImport
        | SyntaxKind::ImportItems
        | SyntaxKind::ImportItemPath
        | SyntaxKind::RenamedImportItem
        | SyntaxKind::ModuleInclude => {
            return;
        }
        _ => {}
    }

    if ignore_commands
        && matches!(
            node.kind(),
            SyntaxKind::FuncCall
                | SyntaxKind::Args
                | SyntaxKind::SetRule
                | SyntaxKind::ShowRule
                | SyntaxKind::LetBinding
        )
    {
        collect_command_content_prose(node, offset, ranges);
        return;
    }

    if matches!(
        node.kind(),
        SyntaxKind::Text | SyntaxKind::Space | SyntaxKind::Parbreak | SyntaxKind::SmartQuote
    ) {
        ranges.push(offset..offset + node.len());
        return;
    }

    let mut child_offset = offset;
    for child in node.children() {
        collect_prose_ranges(&child, child_offset, ignore_commands, ranges);
        child_offset += child.len();
    }
}

/// Command syntax is code, but square-bracket content arguments switch back to
/// markup. Preserve those islands so text in constructs such as
/// `#figure([caption])` remains eligible for spelling and autocorrection.
fn collect_command_content_prose(
    node: &SyntaxNode,
    offset: usize,
    ranges: &mut Vec<std::ops::Range<usize>>,
) {
    let mut child_offset = offset;
    for child in node.children() {
        if child.kind() == SyntaxKind::ContentBlock {
            collect_prose_ranges(&child, child_offset, true, ranges);
        } else {
            collect_command_content_prose(&child, child_offset, ranges);
        }
        child_offset += child.len();
    }
}

fn is_word_byte(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-'
}

fn document_symbols_for(text: &str) -> DocumentSymbolsResponse {
    let root = parse(text);
    let mut outline = Vec::new();
    let mut figures = Vec::new();
    collect_symbols(&root, 0, text, &mut outline, &mut figures);

    let mut labels: BTreeMap<String, (usize, usize)> = BTreeMap::new();
    let mut uses: BTreeMap<String, Vec<(usize, usize)>> = BTreeMap::new();
    collect_references(&root, 0, text, &mut labels, &mut uses);
    let references = build_reference_groups(labels, uses);

    DocumentSymbolsResponse {
        outline,
        figures,
        references,
    }
}

fn collect_references(
    node: &SyntaxNode,
    offset: usize,
    text: &str,
    labels: &mut BTreeMap<String, (usize, usize)>,
    uses: &mut BTreeMap<String, Vec<(usize, usize)>>,
) {
    let end = offset + node.len();
    match node.kind() {
        SyntaxKind::Label => {
            let raw = text.get(offset..end).unwrap_or("");
            let name = raw.trim_start_matches('<').trim_end_matches('>').to_string();
            if !name.is_empty() {
                labels.entry(name).or_insert((offset, end));
            }
        }
        SyntaxKind::Ref => {
            let raw = text.get(offset..end).unwrap_or("");
            if let Some(name) = ref_target_name(raw) {
                uses.entry(name).or_default().push((offset, end));
            }
        }
        _ => {}
    }

    let mut child_offset = offset;
    for child in node.children() {
        collect_references(child, child_offset, text, labels, uses);
        child_offset += child.len();
    }
}

fn ref_target_name(raw: &str) -> Option<String> {
    let rest = raw.strip_prefix('@')?;
    let name: String = rest
        .chars()
        .take_while(|character| {
            character.is_alphanumeric()
                || matches!(*character, '_' | '-' | '.' | ':')
        })
        .collect();
    (!name.is_empty()).then_some(name)
}

fn build_reference_groups(
    labels: BTreeMap<String, (usize, usize)>,
    uses: BTreeMap<String, Vec<(usize, usize)>>,
) -> Vec<ReferenceGroup> {
    let mut names: HashSet<String> = HashSet::new();
    names.extend(labels.keys().cloned());
    names.extend(uses.keys().cloned());

    let mut groups: Vec<ReferenceGroup> = names
        .into_iter()
        .map(|name| {
            let source = labels.get(&name).copied();
            let group_uses = uses
                .get(&name)
                .map(|ranges| {
                    ranges
                        .iter()
                        .map(|(start, end)| SymbolRange {
                            start_utf8: *start,
                            end_utf8: *end,
                        })
                        .collect()
                })
                .unwrap_or_default();
            ReferenceGroup {
                name,
                has_source: source.is_some(),
                source_start_utf8: source.map(|(start, _)| start).unwrap_or(0),
                source_end_utf8: source.map(|(_, end)| end).unwrap_or(0),
                uses: group_uses,
            }
        })
        .collect();

    groups.sort_by_key(|group| {
        let source_position = if group.has_source {
            group.source_start_utf8
        } else {
            usize::MAX
        };
        let first_use = group
            .uses
            .first()
            .map(|range| range.start_utf8)
            .unwrap_or(usize::MAX);
        source_position.min(first_use)
    });
    groups
}

fn collect_symbols(
    node: &SyntaxNode,
    offset: usize,
    text: &str,
    outline: &mut Vec<OutlineItem>,
    figures: &mut Vec<FigureItem>,
) {
    match node.kind() {
        SyntaxKind::Heading => {
            let end = offset + node.len();
            let raw = text.get(offset..end).unwrap_or("");
            let level = raw.chars().take_while(|character| *character == '=').count().max(1);
            let title = strip_trailing_label(raw.trim_start_matches('=').trim());
            outline.push(OutlineItem {
                title,
                level,
                start_utf8: offset,
                end_utf8: end,
            });
        }
        SyntaxKind::FuncCall => {
            if let Some(name) = func_call_name(node) {
                if name == "figure" || name == "table" {
                    let end = offset + node.len();
                    let raw = text.get(offset..end).unwrap_or("");
                    let kind = if name == "table" || raw.contains("table(") {
                        "table"
                    } else {
                        "figure"
                    };
                    let caption = extract_caption(raw).filter(|caption| !caption.is_empty());
                    let label = trailing_label_after(text, end);
                    let title = caption.unwrap_or_else(|| {
                        if !label.is_empty() {
                            label.clone()
                        } else if kind == "table" {
                            "Table".to_string()
                        } else {
                            "Figure".to_string()
                        }
                    });
                    figures.push(FigureItem {
                        title,
                        kind: kind.to_string(),
                        label,
                        start_utf8: offset,
                        end_utf8: end,
                    });
                    // Don't descend: a table or image wrapped in this figure
                    // shouldn't be listed a second time.
                    return;
                }
            }
        }
        _ => {}
    }

    let mut child_offset = offset;
    for child in node.children() {
        collect_symbols(child, child_offset, text, outline, figures);
        child_offset += child.len();
    }
}

fn func_call_name(node: &SyntaxNode) -> Option<String> {
    for child in node.children() {
        match child.kind() {
            SyntaxKind::Ident => return Some(child.leaf_text().to_string()),
            SyntaxKind::FieldAccess => return field_access_last_ident(child),
            SyntaxKind::Args => break,
            _ => {}
        }
    }
    None
}

fn field_access_last_ident(node: &SyntaxNode) -> Option<String> {
    let mut last = None;
    for child in node.children() {
        if child.kind() == SyntaxKind::Ident {
            last = Some(child.leaf_text().to_string());
        }
    }
    last
}

fn extract_caption(raw: &str) -> Option<String> {
    let index = raw.find("caption:")?;
    let after = raw.get(index + "caption:".len()..)?.trim_start();
    if let Some(rest) = after.strip_prefix('[') {
        Some(clean_caption_text(balanced_content(rest, b'[', b']')))
    } else if after.starts_with('"') {
        read_quoted_string(after).map(|(value, _)| value.to_string())
    } else {
        None
    }
}

fn balanced_content(text: &str, open: u8, close: u8) -> &str {
    let bytes = text.as_bytes();
    let mut depth = 1usize;
    let mut index = 0usize;
    while index < bytes.len() {
        match bytes[index] {
            b'\\' => {
                index += 2;
                continue;
            }
            byte if byte == open => depth += 1,
            byte if byte == close => {
                depth -= 1;
                if depth == 0 {
                    return &text[..index];
                }
            }
            _ => {}
        }
        index += 1;
    }
    text
}

fn clean_caption_text(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn strip_trailing_label(title: &str) -> String {
    let trimmed = title.trim_end();
    if trimmed.ends_with('>') {
        if let Some(open) = trimmed.rfind('<') {
            return trimmed[..open].trim_end().to_string();
        }
    }
    trimmed.to_string()
}

fn trailing_label_after(text: &str, end: usize) -> String {
    let after = text.get(end..).unwrap_or("");
    let trimmed = after.trim_start_matches([' ', '\t']);
    if let Some(rest) = trimmed.strip_prefix('<') {
        if let Some(close) = rest.find('>') {
            return rest[..close].to_string();
        }
    }
    String::new()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn single_file(text: &str) -> HashMap<String, String> {
        let mut files = HashMap::new();
        files.insert("main.typ".to_string(), text.to_string());
        files
    }

    fn test_completions_for(text: &str, offset: usize, paths: &[String]) -> Vec<Completion> {
        completions_for(text, offset, "", paths, "", "", &single_file(text), "main.typ", None)
    }

    #[test]
    fn reports_parse_diagnostics() {
        let diagnostics = syntax_diagnostics("main.typ", "#let x = ");
        assert!(!diagnostics.is_empty());
    }

    #[test]
    fn returns_completions() {
        assert!(!test_completions_for("#", 1, &[]).is_empty());
    }

    #[test]
    fn completion_replaces_command_prefix_without_hash() {
        let completions = test_completions_for("#im", 3, &[]);
        let image = completions
            .into_iter()
            .find(|completion| completion.label == "image")
            .unwrap();

        // The autocomplete engine inserts a call snippet and replaces only the
        // typed identifier (`im`), leaving the leading `#` intact.
        assert!(image.insert_text.starts_with("image("));
        assert_eq!(image.insert_text_format, "snippet");
        assert_eq!(image.replace_start_utf8, 1);
        assert_eq!(image.replace_end_utf8, 3);
    }

    #[test]
    fn completes_standard_library_functions_in_code_context() {
        // Regression: `#tex` used to offer nothing, so the editor flagged `tex`
        // as an unknown variable instead of suggesting `text`. The real
        // autocomplete engine now offers the whole standard library.
        let completions = test_completions_for("#tex", 4, &[]);
        let text = completions
            .into_iter()
            .find(|completion| completion.label == "text")
            .expect("text() should be offered as a completion");

        assert!(text.insert_text.starts_with("text("));
        assert_eq!(text.insert_text_format, "snippet");
        assert_eq!(text.replace_start_utf8, 1);
        assert_eq!(text.replace_end_utf8, 4);
    }

    #[test]
    fn completes_local_let_bindings() {
        // The autocomplete engine resolves user-defined bindings, which the old
        // hardcoded list never could.
        let text = "#let theorem = 1\n#theo";
        let completions = test_completions_for(text, text.len(), &[]);
        assert!(
            completions
                .iter()
                .any(|completion| completion.label == "theorem"),
            "a local #let binding should be offered as a completion"
        );
    }

    #[test]
    fn completes_keywords_in_code_context() {
        // Keywords come from the engine's grammar-aware code completions.
        let completions = test_completions_for("#imp", 4, &[]);
        assert!(
            completions
                .iter()
                .any(|completion| completion.label.starts_with("import")),
            "import should be offered after `#imp`"
        );
    }

    #[test]
    fn does_not_offer_library_functions_in_plain_prose() {
        // Markup prose stays clean — typing a word must not suggest functions.
        let completions = test_completions_for("the text", 3, &[]);
        assert!(
            !completions.iter().any(|completion| completion.label == "text"),
            "plain prose should not surface library function completions"
        );
    }

    #[test]
    fn extracts_outline_and_figures() {
        let text = "= Intro\n\nBody text.\n\n== Details <sec:d>\n\n#figure(image(\"a.png\"), caption: [A picture]) <fig:a>\n\n#figure(table(columns: 2), caption: [A table]) <tab:b>\n";
        let symbols = document_symbols_for(text);

        assert_eq!(symbols.outline.len(), 2);
        assert_eq!(symbols.outline[0].title, "Intro");
        assert_eq!(symbols.outline[0].level, 1);
        assert_eq!(symbols.outline[1].title, "Details");
        assert_eq!(symbols.outline[1].level, 2);

        assert_eq!(symbols.figures.len(), 2);
        assert_eq!(symbols.figures[0].title, "A picture");
        assert_eq!(symbols.figures[0].kind, "figure");
        assert_eq!(symbols.figures[0].label, "fig:a");
        assert_eq!(symbols.figures[1].title, "A table");
        assert_eq!(symbols.figures[1].kind, "table");
        assert_eq!(symbols.figures[1].label, "tab:b");

        // The text body before the first heading offset is correct.
        assert!(symbols.outline[0].start_utf8 < symbols.outline[1].start_utf8);
    }

    #[test]
    fn groups_references_by_label() {
        let text = "= Intro <sec:intro>\n\nSee @sec:intro and also @sec:intro.\n\nA dangling @missing reference.\n";
        let symbols = document_symbols_for(text);

        let intro = symbols
            .references
            .iter()
            .find(|group| group.name == "sec:intro")
            .expect("sec:intro group");
        assert!(intro.has_source);
        assert_eq!(intro.uses.len(), 2);

        let missing = symbols
            .references
            .iter()
            .find(|group| group.name == "missing")
            .expect("missing group");
        assert!(!missing.has_source);
        assert_eq!(missing.uses.len(), 1);
    }

    #[test]
    fn plain_prose_offers_no_completions() {
        // A bare word in markup (no `#`) is prose, not code — the engine offers
        // nothing so completions never pop up mid-sentence.
        assert!(test_completions_for("im", 2, &[]).is_empty());
    }

    #[test]
    fn completes_field_access_methods() {
        // Field access is resolved by evaluating the receiver — `calc` is the
        // standard-library math module, so `calc.ab` offers `abs`.
        let text = "#calc.ab";
        let completions = test_completions_for(text, text.len(), &[]);
        assert!(
            completions
                .iter()
                .any(|completion| completion.label == "abs"),
            "calc.ab should offer the `abs` field"
        );
    }

    #[test]
    fn completion_keeps_code_prefix_without_hash_command() {
        let text = "#let x = im";
        let completions = test_completions_for(text, text.len(), &[]);
        let image = completions
            .into_iter()
            .find(|completion| completion.label == "image")
            .unwrap();

        assert!(image.insert_text.starts_with("image("));
        assert_eq!(image.insert_text_format, "snippet");
        assert_eq!(image.replace_start_utf8, 9);
        assert_eq!(image.replace_end_utf8, 11);
    }

    #[test]
    fn completes_image_paths_inside_image_call() {
        let paths = vec![
            "Images/Atom.svg".to_string(),
            "chapters/intro.typ".to_string(),
        ];
        let text = "#image(\"Im\")";
        let completions = test_completions_for(text, 10, &paths);

        assert_eq!(completions.len(), 1);
        assert_eq!(completions[0].label, "Images/Atom.svg");
        assert_eq!(completions[0].replace_start_utf8, 8);
        assert_eq!(completions[0].replace_end_utf8, 10);
    }

    #[test]
    fn completes_typst_paths_inside_include_call() {
        let paths = vec![
            "Images/Atom.svg".to_string(),
            "chapters/intro.typ".to_string(),
        ];
        let text = "#include \"chap\"";
        let completions = test_completions_for(text, 14, &paths);

        assert_eq!(completions.len(), 1);
        assert_eq!(completions[0].label, "chapters/intro.typ");
        assert_eq!(completions[0].replace_start_utf8, 10);
        assert_eq!(completions[0].replace_end_utf8, 14);
    }

    #[test]
    fn official_docs_urls_for_standard_functions() {
        assert_eq!(
            official_docs_url("figure").as_deref(),
            Some("https://typst.app/docs/reference/model/figure/")
        );
        assert_eq!(
            official_docs_url("image").as_deref(),
            Some("https://typst.app/docs/reference/visualize/image/")
        );
        assert_eq!(
            official_docs_url("image.decode").as_deref(),
            Some("https://typst.app/docs/reference/visualize/image/")
        );
        assert_eq!(official_docs_url("diagram"), None);
    }

    #[test]
    fn doc_references_link_to_official_documentation() {
        assert_eq!(
            typst_docs_to_markdown("Often, an @image[image]."),
            "Often, an [image](https://typst.app/docs/reference/visualize/image/)."
        );
        let scoped = typst_docs_to_markdown("See @figure.caption for details.");
        assert!(
            scoped.contains("[caption](https://typst.app/docs/reference/model/figure/)"),
            "{scoped}"
        );
    }

    #[test]
    fn doc_markup_handles_native_example_blocks() {
        let doc = "Intro.\n\n#example(\n  title: \"Customizing the figure kind\",\n  ```\n  #figure(\n    circle(radius: 10pt),\n  )\n  ```\n)\n\nOutro.";
        let formatted = typst_docs_to_markdown(doc);
        assert!(formatted.contains("### Customizing the figure kind"), "{formatted}");
        assert!(!formatted.contains("#example("), "{formatted}");
        assert!(formatted.contains("Outro."), "{formatted}");
    }

    #[test]
    fn doc_markup_picks_long_wording() {
        assert_eq!(
            format_doc_site_markup("#short-or-long[Page Level][Page-level columns]."),
            "Page-level columns."
        );
    }

    #[test]
    fn native_help_emits_signature_fence_with_flags() {
        let help = native_function_help("figure").unwrap();
        assert!(help.starts_with("```typst-signature element\nfigure(\n"), "{help}");
        assert!(help.contains("\nflags: required positional"), "{help}");
        assert!(help.contains("\nflags: named settable"), "{help}");
        assert!(help.contains("\ndefault: none"), "{help}");
        assert!(!help.contains("(named)"), "{help}");

        let range = native_function_help("range").unwrap();
        assert!(range.starts_with("```typst-signature\nrange(\n"), "{range}");
    }

    #[test]
    fn native_docs_convert_short_or_long_markup() {
        assert_eq!(
            typst_docs_to_markdown(
                "= #short-or-long[Breaking Out][Breaking out of columns] <breaking-out>"
            ),
            "## Breaking out of columns"
        );
        let columns = native_function_help("columns").unwrap();
        assert!(!columns.contains("#short-or-long"), "{columns}");
        assert!(columns.contains("Breaking out of columns"), "{columns}");
    }

    #[test]
    fn doc_markup_renders_param_references_inline() {
        assert_eq!(
            format_doc_site_markup("See #the-param[edge][corner-radius]."),
            "See `edge.corner-radius`."
        );
    }

    #[test]
    fn doc_markup_formats_examples_as_titled_code() {
        let doc = "Intro.\n#example(title: \"Customization\", ```typ\n#diagram(node((0,0)))\n```)\nOutro.";
        let formatted = format_doc_site_markup(doc);
        assert!(formatted.contains("### Customization"), "{formatted}");
        assert!(formatted.contains("```typst\n#diagram(node((0,0)))\n```"), "{formatted}");
        assert!(!formatted.contains("#example("), "{formatted}");
    }

    #[test]
    fn doc_markup_fences_standalone_illustration_calls() {
        let doc = "Axes:\n#stack(\n  dir: ltr,\n  fletcher.diagram(\n    node((0,0), $(0,0)$),\n  ),\n)\nDone.";
        let formatted = format_doc_site_markup(doc);
        assert!(formatted.contains("```typst\n#stack("), "{formatted}");
        assert!(formatted.contains(")\n```"), "{formatted}");
        assert!(formatted.contains("Done."), "{formatted}");
    }

    #[test]
    fn doc_markup_leaves_prose_calls_alone() {
        let doc = "Wrap with #box(..) to keep it inline.";
        assert_eq!(format_doc_site_markup(doc), doc);
        let trailing = "#image(\"a\") is nice.";
        assert_eq!(format_doc_site_markup(trailing), trailing);
    }

    #[test]
    fn reference_context_offers_only_labels() {
        let (_local, cache) = test_package_storage();
        write_test_package(&cache);
        let text = "#import \"@preview/fletcher:0.5.8\": *\n@";
        let completions = completions_for(
            text,
            text.len(),
            "",
            &[],
            "",
            cache.to_str().unwrap(),
            &single_file(text),
            "main.typ",
            None,
        );
        assert!(completions.iter().all(|completion| completion.kind == "reference"));
    }

    #[test]
    fn completes_installed_package_specs_inside_import_string() {
        let (_local, cache) = test_package_storage();
        write_test_package(&cache);
        let text = "#import \"@pre";
        let completions = completions_for(
            text,
            text.len(),
            "",
            &[],
            "",
            cache.to_str().unwrap(),
            &single_file(text),
            "main.typ",
            None,
        );

        assert!(completions
            .iter()
            .any(|completion| completion.label == "@preview/fletcher:0.5.8"));
    }

    #[test]
    fn completes_exports_from_wildcard_package_import() {
        let (_local, cache) = test_package_storage();
        write_test_package(&cache);
        let text = "#import \"@preview/fletcher:0.5.8\": *\n#di";
        let completions = completions_for(
            text,
            text.len(),
            "",
            &[],
            "",
            cache.to_str().unwrap(),
            &single_file(text),
            "main.typ",
            None,
        );
        let diagram = completions
            .iter()
            .find(|completion| completion.label == "diagram")
            .unwrap();

        assert_eq!(diagram.kind, "function");
        assert_eq!(diagram.insert_text, "diagram($0)");
        assert_eq!(diagram.replace_start_utf8, text.len() - 2);
        assert_eq!(diagram.replace_end_utf8, text.len());
    }

    #[test]
    fn completes_exports_inside_package_import_list() {
        let (_local, cache) = test_package_storage();
        write_test_package(&cache);
        let text = "#import \"@preview/fletcher:0.5.8\": di";
        let completions = completions_for(
            text,
            text.len(),
            "",
            &[],
            "",
            cache.to_str().unwrap(),
            &single_file(text),
            "main.typ",
            None,
        );
        let diagram = completions
            .iter()
            .find(|completion| completion.label == "diagram")
            .unwrap();

        assert_eq!(diagram.insert_text, "diagram");
        assert_eq!(diagram.insert_text_format, "plain_text");
        assert_eq!(diagram.replace_start_utf8, text.len() - 2);
        assert_eq!(diagram.replace_end_utf8, text.len());
    }

    #[test]
    fn completes_explicitly_imported_package_symbols() {
        let (_local, cache) = test_package_storage();
        write_test_package(&cache);
        let text = "#import \"@preview/fletcher:0.5.8\" as fletcher: diagram, node\n#no";
        let completions = completions_for(
            text,
            text.len(),
            "",
            &[],
            "",
            cache.to_str().unwrap(),
            &single_file(text),
            "main.typ",
            None,
        );

        assert!(completions
            .iter()
            .any(|completion| completion.label == "node"));
    }

    #[test]
    fn completes_exports_from_package_module_alias() {
        let (_local, cache) = test_package_storage();
        write_test_package(&cache);
        let text = "#import \"@preview/fletcher:0.5.8\" as fletcher\n#fletcher.di";
        let completions = completions_for(
            text,
            text.len(),
            "",
            &[],
            "",
            cache.to_str().unwrap(),
            &single_file(text),
            "main.typ",
            None,
        );

        assert!(completions
            .iter()
            .any(|completion| completion.label == "diagram"));
    }

    #[test]
    fn returns_signature_help_for_imported_package_function() {
        let (_local, cache) = test_package_storage();
        write_test_package(&cache);
        let text = "#import \"@preview/fletcher:0.5.8\": *\n#diagram(";
        let signature =
            signature_help_for(text, text.len(), "", cache.to_str().unwrap()).unwrap();

        assert_eq!(signature.signatures[0].label, "diagram(..children)");
        assert_eq!(signature.signatures[0].parameters[0].label, "..children");
    }

    #[test]
    fn returns_signature_help_for_package_alias_function() {
        let (_local, cache) = test_package_storage();
        write_test_package(&cache);
        let text = "#import \"@preview/fletcher:0.5.8\" as fletcher\n#fletcher.diagram(";
        let signature =
            signature_help_for(text, text.len(), "", cache.to_str().unwrap()).unwrap();

        assert_eq!(signature.signatures[0].label, "diagram(..children)");
    }

    #[test]
    fn signature_help_names_the_call_it_describes() {
        // Two calls of one function share a signature; the opening
        // parenthesis is what tells them apart.
        let text = "#figure(image(\"a.png\"), caption: [é])\n#image(";
        let inner_paren = text.find("image(").unwrap() + "image".len();
        let inner = signature_help_for(text, inner_paren + 1, "", "").unwrap();
        assert_eq!(inner.call_start, Some(inner_paren));

        let in_caption = text.find(", caption").unwrap() + 2;
        let outer = signature_help_for(text, in_caption, "", "").unwrap();
        assert_eq!(outer.call_start, Some("#figure".len()));

        let last = signature_help_for(text, text.len(), "", "").unwrap();
        assert_eq!(last.call_start, Some(text.len() - 1));
    }

    #[test]
    fn returns_typst_metadata_for_builtin_image() {
        let text = "#image(";
        let signature = signature_help_for(text, text.len(), "", "").unwrap();
        let signature = &signature.signatures[0];

        assert!(signature.label.starts_with("image(source: image, alt:"));
        assert!(
            signature.label.contains("fit: \"contain\" | \"cover\" | \"stretch\""),
            "{}",
            signature.label
        );
        assert!(signature.label.contains("format:"));
        assert!(signature.label.contains("icc:"));
        assert!(signature.label.contains("page: int"));
        assert!(signature.label.ends_with(" -> image"));
        assert_eq!(signature.parameters[0].label, "source");
        assert!(signature.parameters[0]
            .documentation
            .contains("A path to an image file or raw bytes"));

        let hover = hover_for(text, 3, "", "", &HashMap::new(), "main.typ", None).unwrap();
        assert!(hover.text.contains("A raster or vector graphic."));
        assert!(hover.text.contains("# Positional Parameters"));
        assert!(hover.text.contains("# Named Parameters"));
        assert!(hover.text.contains("## scaling"));
    }

    fn test_package_storage() -> (PathBuf, PathBuf) {
        let stamp = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!("typeset-lang-test-{stamp}"));
        let local = root.join("local");
        let cache = root.join("cache");
        fs::create_dir_all(&local).unwrap();
        fs::create_dir_all(&cache).unwrap();
        (local, cache)
    }

    fn write_test_package(cache: &Path) {
        let package = cache.join("preview/fletcher/0.5.8");
        fs::create_dir_all(package.join("src")).unwrap();
        fs::write(
            package.join("typst.toml"),
            r#"
[package]
name = "fletcher"
version = "0.5.8"
entrypoint = "src/exports.typ"
description = "Draw diagrams."
"#,
        )
        .unwrap();
        fs::write(
            package.join("src/exports.typ"),
            r#"
#import "diagram.typ": *
#import "node.typ": node
#import "shapes.typ"
"#,
        )
        .unwrap();
        fs::write(
            package.join("src/diagram.typ"),
            r#"
/// Draw a diagram.
#let diagram(
  ..children,
) = children
"#,
        )
        .unwrap();
        fs::write(package.join("src/node.typ"), "#let node(body) = body\n").unwrap();
        fs::write(package.join("src/shapes.typ"), "#let circle() = none\n").unwrap();
    }

    #[test]
    fn returns_hover() {
        let hover = hover_for(
            "#image(\"a.png\")",
            3,
            "",
            "",
            &HashMap::new(),
            "main.typ",
            None,
        )
        .unwrap();
        assert!(hover.text.contains("A raster or vector graphic."));
        assert!(hover.text.contains("put it into a [box](https://typst.app/docs/reference/layout/box/)."));
    }

    #[test]
    fn returns_hover_for_columns_call() {
        let text = "#columns(2)[Hello]";
        let offset = text.find("columns").unwrap() + "columns".len() - 1;
        let hover = hover_for(text, offset, "", "", &HashMap::new(), "main.typ", None)
            .expect("#columns should be recognized as Typst code");

        assert!(hover.text.contains("columns"), "{}", hover.text);
    }

    #[test]
    fn returns_hover_documentation_for_imported_package_function() {
        let (_local, cache) = test_package_storage();
        write_test_package(&cache);
        let text = "#import \"@preview/fletcher:0.5.8\": *\n#diagram()";
        let offset = text.rfind("diagram").unwrap() + 3;
        let hover = hover_for(
            text,
            offset,
            "",
            cache.to_str().unwrap(),
            &HashMap::new(),
            "main.typ",
            None,
        )
        .unwrap();

        assert!(hover.text.contains("let diagram(..children);"), "{}", hover.text);
        assert!(hover.text.contains("Draw a diagram."), "{}", hover.text);
    }

    #[test]
    fn returns_hover_documentation_for_package_alias_function() {
        let (_local, cache) = test_package_storage();
        write_test_package(&cache);
        let text = "#import \"@preview/fletcher:0.5.8\" as fletcher\n#fletcher.diagram()";
        let offset = text.rfind("diagram").unwrap() + 3;
        let hover = hover_for(
            text,
            offset,
            "",
            cache.to_str().unwrap(),
            &HashMap::new(),
            "main.typ",
            None,
        )
        .unwrap();

        assert_eq!(&text[hover.start_utf8..hover.end_utf8], "fletcher.diagram");
        assert!(hover.text.contains("let diagram(..children);"), "{}", hover.text);
        assert!(hover.text.contains("Draw a diagram."), "{}", hover.text);
    }

    #[test]
    fn suppresses_plain_text_hover() {
        assert!(hover_for(
            "This is plain text",
            11,
            "",
            "",
            &HashMap::new(),
            "main.typ",
            None,
        )
        .is_none());
    }

    #[test]
    fn suppresses_builtin_function_name_in_plain_text() {
        let text = "This image is plain text";
        let offset = text.find("image").unwrap() + 2;
        assert!(hover_for(text, offset, "", "", &HashMap::new(), "main.typ", None).is_none());
    }

    #[test]
    fn keyword_hover_documents_import() {
        let text = "#import \"utils.typ\": a";
        let offset = text.find("import").unwrap() + 3;
        let hover = hover_for(text, offset, "", "", &HashMap::new(), "main.typ", None).unwrap();
        assert_eq!(&text[hover.start_utf8..hover.end_utf8], "import");
        assert!(hover.text.contains("Imports definitions"), "{}", hover.text);
        assert_eq!(
            hover.documentation_url.as_deref(),
            Some("https://typst.app/docs/reference/scripting/#modules")
        );
    }

    #[test]
    fn keyword_hover_resolves_in_to_enclosing_loop() {
        let text = "#for x in range(3) [body]";
        let offset = text.find(" in ").unwrap() + 2;
        let hover = hover_for(text, offset, "", "", &HashMap::new(), "main.typ", None).unwrap();
        assert!(hover.text.contains("Repeats its body"), "{}", hover.text);
    }

    #[test]
    fn keyword_signature_help_for_import_line() {
        let text = "#import \"@preview/cetz:0.3.1\": ";
        let help = signature_help_for(text, text.len(), "", "").unwrap();
        assert!(
            help.signatures[0].label.contains("#import \"utils.typ\": rect, item"),
            "{}",
            help.signatures[0].label
        );
        assert!(help.signatures[0].parameters.is_empty());
        assert_eq!(
            help.documentation_url.as_deref(),
            Some("https://typst.app/docs/reference/scripting/#modules")
        );
        assert_eq!(help.call_start, None);
    }

    #[test]
    fn keyword_signature_help_after_set_rule_call() {
        let text = "#set text(size: 11pt)";
        let help = signature_help_for(text, text.len(), "", "").unwrap();
        assert!(
            help.signatures[0].label.starts_with("#set"),
            "{}",
            help.signatures[0].label
        );
    }

    #[test]
    fn keyword_signature_help_stays_out_of_bodies() {
        let text = "#if true [some words]";
        let offset = text.find("words").unwrap() + 2;
        assert!(signature_help_for(text, offset, "", "").is_none());
        assert!(signature_help_for("Just prose here", 8, "", "").is_none());
    }

    #[test]
    fn returns_hover_inside_multiline_code_block() {
        let text = "#{\n  image(\"a.png\")\n}";
        let offset = text.find("image").unwrap() + 2;
        let hover = hover_for(text, offset, "", "", &HashMap::new(), "main.typ", None).unwrap();
        assert!(hover.text.contains("A raster or vector graphic."));
    }

    #[test]
    fn resolves_definitions_and_references_across_open_files() {
        let main = "#import \"defs.typ\": greet\n#greet(\"Ada\")";
        let defs = "#let greet(name) = [Hello #name]";
        let files = HashMap::from([
            ("main.typ".to_string(), main.to_string()),
            ("defs.typ".to_string(), defs.to_string()),
        ]);
        let offset = main.rfind("greet").unwrap() + 2;

        let definition = definition_for(&files, "main.typ", offset).unwrap();
        assert_eq!(definition.path, "defs.typ");
        assert_eq!(&defs[definition.start_utf8..definition.end_utf8], "greet");

        let references = references_for(&files, "main.typ", offset);
        assert!(references.iter().any(|location| location.path == "defs.typ"));
        assert!(references.iter().any(|location| location.path == "main.typ"));
    }

    #[test]
    fn renames_an_identifier_across_open_files() {
        let main = "#import \"defs.typ\": greet\n#greet(\"Ada\")";
        let defs = "#let greet(name) = [Hello #name]";
        let files = HashMap::from([
            ("main.typ".to_string(), main.to_string()),
            ("defs.typ".to_string(), defs.to_string()),
        ]);
        let offset = main.rfind("greet").unwrap() + 2;

        let preparation = rename_target_for(&files, "main.typ", offset)
            .unwrap()
            .preparation();
        assert_eq!(&main[preparation.start_utf8..preparation.end_utf8], "greet");
        assert_eq!(preparation.placeholder, "greet");

        let edit = rename_for(&files, "main.typ", offset, "welcome").unwrap();
        assert_eq!(edit.files.len(), 2);
        let changed = edit
            .files
            .iter()
            .map(|file| {
                let mut text = files[&file.path].clone();
                for edit in file.edits.iter().rev() {
                    text.replace_range(edit.start_utf8..edit.end_utf8, &edit.text);
                }
                (file.path.clone(), text)
            })
            .collect::<HashMap<_, _>>();
        assert_eq!(changed["defs.typ"], "#let welcome(name) = [Hello #name]");
        assert_eq!(changed["main.typ"], "#import \"defs.typ\": welcome\n#welcome(\"Ada\")");
    }

    #[test]
    fn renames_labels_without_replacing_their_delimiters() {
        let text = "= Result <answer>\nSee @answer.";
        let files = single_file(text);
        let offset = text.rfind("answer").unwrap() + 2;
        let edit = rename_for(&files, "main.typ", offset, "result").unwrap();
        let mut changed = text.to_string();
        for edit in edit.files[0].edits.iter().rev() {
            changed.replace_range(edit.start_utf8..edit.end_utf8, &edit.text);
        }
        assert_eq!(changed, "= Result <result>\nSee @result.");
    }

    #[test]
    fn does_not_rename_standard_library_symbols_or_invalid_identifiers() {
        let text = "#image(\"plot.svg\")";
        let files = single_file(text);
        let offset = text.find("image").unwrap() + 2;
        assert!(rename_target_for(&files, "main.typ", offset).is_none());

        let local = "#let value = 1\n#value";
        let files = single_file(local);
        let offset = local.rfind("value").unwrap() + 2;
        assert!(rename_for(&files, "main.typ", offset, "not valid").is_none());
    }

    #[test]
    fn returns_nested_selection_ranges_from_the_syntax_tree() {
        let text = "#let value = image(\"plot.svg\", width: 10cm)";
        let caret = text.find("plot.svg").unwrap() + 4;
        let ranges = selection_ranges_for(text, caret, caret);

        assert!(!ranges.is_empty());
        assert!(ranges.windows(2).all(|pair| {
            pair[0].start_utf8 >= pair[1].start_utf8
                && pair[0].end_utf8 <= pair[1].end_utf8
        }));
        let selected = ranges
            .iter()
            .map(|range| &text[range.start_utf8..range.end_utf8])
            .collect::<Vec<_>>();
        assert!(selected.contains(&"\"plot.svg\""));
        assert_eq!(selected.last(), Some(&text));
    }

    #[test]
    fn selection_ranges_enclose_an_existing_selection() {
        let text = "#let value = (1 + 2) * 3";
        let start = text.find("1 + 2").unwrap();
        let end = start + "1 + 2".len();
        let ranges = selection_ranges_for(text, start, end);

        assert!(ranges.iter().all(|range| {
            range.start_utf8 <= start && end <= range.end_utf8
        }));
        assert!(ranges.iter().any(|range| {
            &text[range.start_utf8..range.end_utf8] == "(1 + 2)"
        }));
    }

    #[test]
    fn formats_document_as_a_single_text_edit() {
        let text = "#let add(a,b)={a+b}\n#add(1,2)";
        let edit = format_for("main.typ", text, 0, text.len(), false).unwrap();
        let mut formatted = text.to_string();
        formatted.replace_range(edit.start_utf8..edit.end_utf8, &edit.text);

        assert_ne!(formatted, text);
        assert!(formatted.contains("#let add(a, b)"), "{formatted}");
    }

    #[test]
    fn offers_heading_depth_code_actions() {
        let text = "== Details\n";
        let actions = code_actions_for("main.typ", text, 4, 4);
        assert_eq!(
            actions.iter().map(|action| action.title.as_str()).collect::<Vec<_>>(),
            vec!["Decrease depth of heading", "Increase depth of heading"]
        );
        assert_eq!(actions[0].edit.text, "=");
        assert_eq!(actions[1].edit.text, "===");
    }

    #[test]
    fn offers_equation_layout_code_actions_and_moves_punctuation() {
        let text = "The result is $x + y$.";
        let offset = text.find("x + y").unwrap();
        let actions = code_actions_for("main.typ", text, offset, offset);
        assert_eq!(
            actions.iter().map(|action| action.title.as_str()).collect::<Vec<_>>(),
            vec![
                "Convert to block equation",
                "Convert to multiple-line block equation",
            ]
        );
        assert_eq!(actions[0].edit.text, "$ x + y. $");
        assert_eq!(&text[actions[0].edit.start_utf8..actions[0].edit.end_utf8], "$x + y$.");

        let block = "$ x + y $.";
        let actions = code_actions_for("main.typ", block, 3, 3);
        let multiline = actions
            .iter()
            .find(|action| action.title == "Convert to multiple-line block equation")
            .unwrap();
        assert_eq!(&block[multiline.edit.start_utf8..multiline.edit.end_utf8], block);
        assert_eq!(multiline.edit.text, "$\nx + y.\n$");
    }

    #[test]
    fn reports_what_a_symbol_would_be_inserted_into() {
        // `|` marks the caret.
        let context = |marked: &str| {
            let offset = marked.find('|').unwrap();
            insertion_context_for(&marked.replacen('|', "", 1), offset)
        };
        for math in [
            "$|$",
            "$x|$",
            "$|x$",
            "a $ x + | y $ b",
            "$ frac(a, |b) $",
            "$\n  a &= b \\\n  |\n$",
            "Unclosed $x + |",
            "#figure([$x|$])",
        ] {
            assert_eq!(context(math), "math", "{math}");
        }
        for content in [
            "|",
            "word | word",
            "$x$|",
            "|$x$",
            "costs \\$5 and | more",
            "#let a = |",
            "#f(|)",
            "$ #f(a, |b) $",
            "$ #text[a | b] $",
        ] {
            assert_eq!(context(content), "content", "{content}");
        }
        for literal in [
            "#let a = \"b|c\"",
            "`a|b`",
            "// note |",
            "/* a | b */",
            "$ \"if|f\" $",
        ] {
            assert_eq!(context(literal), "literal", "{literal}");
        }
    }

    #[test]
    fn finds_the_expression_a_selection_covers() {
        // `⟦` and `⟧` mark the selection.
        let check = |marked: &str, expected: &str, is_operand: bool| {
            let start = marked.find('⟦').unwrap();
            let text = marked.replacen('⟦', "", 1);
            let end = text.find('⟧').unwrap();
            let text = text.replacen('⟧', "", 1);
            let found = math_expression_for(&text, start, end).expect(marked);
            assert_eq!(&text[found.start_utf8..found.end_utf8], expected, "{marked}");
            assert_eq!(found.is_operand, is_operand, "{marked}");
        };
        check("a ⟦$x + y$⟧ b", "x + y", false);
        check("a $⟦x + y⟧$ b", "x + y", false);
        check("$ ⟦x + y $⟧", "x + y", false);
        check("$ x +⟦ y + ⟧z $", "y +", false);
        check("$ x^⟦2⟧ + 1 $", "2", true);
        check("$ x⟦^2⟧ + 1 $", "x^2", false);
        check("$ a/⟦b⟧ $", "b", true);
        check("$ ⟦a/⟧b $", "a/b", false);
        check("$ f⟦rac(a⟧, b) $", "frac(a, b)", false);
        check("$ frac(a, ⟦b⟧ + c) $", "b", false);
        check("$ frac(⟦a, b⟧) $", "frac(a, b)", false);
        check("$ x arrow⟦.r⟧ y $", "arrow.r", false);
        check("$ (⟦a + b⟧) $", "a + b", false);
        check("$ ⟦(a + ⟧b) $", "(a + b)", false);
        check("$ a + #text(red)[⟦b⟧] $", "#text(red)[b]", false);
        check("$ α + ⟦β⟧ $", "β", false);
        for none in ["wo⟦rd⟧", "`$⟦x⟧$`", "$x$ ⟦ ⟧ $y$", "$ ⟦ ⟧ $"] {
            let start = none.find('⟦').unwrap();
            let text = none.replacen('⟦', "", 1);
            let end = text.find('⟧').unwrap();
            assert_eq!(math_expression_for(&text.replacen('⟧', "", 1), start, end), None, "{none}");
        }

        let text = "#import \"a.typ\": b\n#let c = 1\n= Title\n#set math.mat(delim: \"[\")\n#set page(width: 1cm)\n$ x $\n#let d = 2";
        let start = text.find("x $").unwrap();
        assert_eq!(
            math_expression_for(text, start, start + 1).unwrap().preamble,
            "#import \"a.typ\": b\n#let c = 1\n#set math.mat(delim: \"[\")\n"
        );
    }

    #[test]
    fn lays_out_an_equation_for_drawing() {
        let root = std::env::temp_dir().join("typeset-equation-layout");
        fs::create_dir_all(&root).unwrap();
        let source = "#set page(width: auto, height: auto, margin: 0pt)\n$ x + sqrt(1/2) $";
        fs::write(root.join("main.typ"), source).unwrap();
        let c = |value: &str| CString::new(value).unwrap();
        let (root, main, none) = (c(root.to_str().unwrap()), c("main.typ"), c("/nonexistent"));
        let response = equation_layout_response(
            root.as_ptr(), main.as_ptr(), none.as_ptr(), none.as_ptr(), std::ptr::null(),
        )
        .unwrap();
        let texts: Vec<_> = response.items.iter().map(|item| item.text.as_str()).collect();
        for text in ["𝑥", "+", "√", "1", "2"] {
            assert_eq!(texts.iter().filter(|found| **found == text).count(), 1, "{texts:?}");
        }
        // The root's line and the fraction's.
        assert_eq!(response.items.iter().filter(|item| item.stroke > 0.0).count(), 2);
        assert!(response.width > 0.0 && response.height > 0.0);
        assert!(response.items.iter().all(|item| item.path.starts_with('M')));
    }

    #[test]
    fn offers_wrap_selection_only_for_markup_or_math() {
        let markup = "Hello world";
        let actions = code_actions_for("main.typ", markup, 0, 5);
        assert_eq!(actions[0].title, "Wrap with content block");
        assert_eq!(actions[0].edit.text, "#[Hello]");

        let code = "#let value = 1";
        let start = code.find("value").unwrap();
        assert!(
            code_actions_for("main.typ", code, start, start + "value".len())
                .iter()
                .all(|action| action.title != "Wrap with content block")
        );
    }

    #[test]
    fn rewrites_package_paths_in_both_directions() {
        let relative = "#image(\"../Images/plot.svg\")";
        let offset = relative.find("plot.svg").unwrap();
        let actions = code_actions_for("chapters/main.typ", relative, offset, offset);
        assert_eq!(actions[0].title, "Convert to absolute path");
        assert_eq!(actions[0].edit.text, "\"/Images/plot.svg\"");

        let absolute = "#image(\"/Images/plot.svg\")";
        let offset = absolute.find("plot.svg").unwrap();
        let actions = code_actions_for("chapters/main.typ", absolute, offset, offset);
        assert_eq!(actions[0].title, "Convert to relative path");
        assert_eq!(actions[0].edit.text, "\"../Images/plot.svg\"");
    }

    #[test]
    fn excludes_code_from_prose_ranges() {
        let ranges = prose_ranges_for("Hello #let x = 1\nWorld", true);
        assert!(!ranges.is_empty());
    }

    #[test]
    fn excludes_quoted_text_from_prose_ranges() {
        let text = "Spell prose but not \"mispelled string\" or `mispelled raw` here";
        let ranges = prose_ranges_for(text, true);
        let prose = ranges
            .into_iter()
            .map(|range| &text[range.start_utf8..range.end_utf8])
            .collect::<Vec<_>>()
            .join("");

        assert!(prose.contains("Spell prose"));
        assert!(prose.contains(" here"));
        assert!(!prose.contains("mispelled string"));
        assert!(!prose.contains("mispelled raw"));
    }

    #[test]
    fn excludes_command_syntax_but_includes_content_arguments_in_prose_ranges() {
        let text = "Spell prose #link(\"https://example.com\")[mispelled argument] and catch typoo";
        let ranges = prose_ranges_for(text, true);
        let prose = ranges
            .into_iter()
            .map(|range| &text[range.start_utf8..range.end_utf8])
            .collect::<Vec<_>>()
            .join("");

        assert!(prose.contains("Spell prose"));
        assert!(prose.contains("and catch typoo"));
        assert!(!prose.contains("link"));
        assert!(!prose.contains("https://example.com"));
        assert!(prose.contains("mispelled argument"));
    }

    #[test]
    fn includes_figure_content_argument_in_prose_ranges() {
        let text = "#figure([This is bhad rheally.])";
        let ranges = prose_ranges_for(text, true);
        let prose = ranges
            .into_iter()
            .map(|range| &text[range.start_utf8..range.end_utf8])
            .collect::<Vec<_>>()
            .join("");

        assert_eq!(prose, "This is bhad rheally.");
    }

    #[test]
    fn excludes_selective_import_bindings_from_prose_ranges() {
        let text = "#import \"@preview/unify:0.8.1\": num,qty,numrange,qtyrange";
        for ignore_commands in [false, true] {
            let ranges = prose_ranges_for(text, ignore_commands);
            assert!(
                ranges.is_empty(),
                "the whole module import must be code; got {} prose ranges",
                ranges.len()
            );
        }
    }

    #[test]
    fn can_include_command_invocations_in_prose_ranges() {
        let text = "Spell prose #link(\"https://example.com\")[mispelled argument] and catch typoo";
        let ranges = prose_ranges_for(text, false);
        let prose = ranges
            .into_iter()
            .map(|range| &text[range.start_utf8..range.end_utf8])
            .collect::<Vec<_>>()
            .join("");

        assert!(prose.contains("Spell prose"));
        assert!(!prose.contains("link"));
        assert!(prose.contains("mispelled argument"));
        assert!(prose.contains("and catch typoo"));
    }

    #[test]
    fn returns_only_semantic_markup_text() {
        let text = "Mispelled prose #let mispelled_name = \"mispelled string\"\n$ mispelled_math $\nMore prose";
        let ranges = prose_ranges_for(text, false);
        let prose = ranges
            .into_iter()
            .map(|range| &text[range.start_utf8..range.end_utf8])
            .collect::<Vec<_>>()
            .join("");

        assert!(prose.contains("Mispelled prose"));
        assert!(prose.contains("More prose"));
        assert!(!prose.contains("mispelled_name"));
        assert!(!prose.contains("mispelled string"));
        assert!(!prose.contains("mispelled_math"));
    }

    #[test]
    fn compiles_typst_to_svg_pdf_and_html() {
        let root = test_workspace("render");
        fs::create_dir_all(&root).unwrap();
        fs::write(root.join("main.typ"), "= Hello\nRendered from embedded Typst.").unwrap();
        let package_path = root.join("packages-local");
        let package_cache_path = root.join("packages-cache");
        fs::create_dir_all(&package_path).unwrap();
        fs::create_dir_all(&package_cache_path).unwrap();

        let root_c = CString::new(root.to_string_lossy().as_bytes()).unwrap();
        let main_c = CString::new("main.typ").unwrap();
        let package_c = CString::new(package_path.to_string_lossy().as_bytes()).unwrap();
        let cache_c = CString::new(package_cache_path.to_string_lossy().as_bytes()).unwrap();

        let svg = compile_svg_response(
            root_c.as_ptr(),
            main_c.as_ptr(),
            package_c.as_ptr(),
            cache_c.as_ptr(),
            std::ptr::null(),
        )
        .unwrap();
        assert!(svg.ok);
        assert!(!svg.pages.is_empty());
        assert!(svg.pages[0].contains("<svg"));
        assert!(svg.source_rects.iter().any(|rect| {
            rect.file == "main.typ" && rect.start_utf8 <= 2 && rect.end_utf8 >= 2
        }));

        let pdf = compile_pdf_response(
            root_c.as_ptr(),
            main_c.as_ptr(),
            package_c.as_ptr(),
            cache_c.as_ptr(),
            std::ptr::null(),
        )
        .unwrap();
        assert!(pdf.ok);
        assert!(pdf.source_rects.iter().any(|rect| {
            rect.file == "main.typ" && rect.start_utf8 <= 2 && rect.end_utf8 >= 2
        }));
        assert!(pdf.pdf_base64.unwrap().len() > 100);

        let html = compile_html_response(
            root_c.as_ptr(),
            main_c.as_ptr(),
            package_c.as_ptr(),
            cache_c.as_ptr(),
            std::ptr::null(),
        )
        .unwrap();
        assert!(html.ok);
        let html_output = html.html.unwrap();
        assert!(html_output.contains("<html"));
        assert!(html_output.contains("Hello"));

        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn compile_overlay_takes_precedence_over_disk() {
        let root = test_workspace("overlay");
        fs::create_dir_all(root.join("Figures")).unwrap();
        fs::write(root.join("main.typ"), "= Disk").unwrap();
        fs::write(
            root.join("Figures/dot.svg"),
            "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"4\" height=\"4\"><rect width=\"4\" height=\"4\"/></svg>",
        )
        .unwrap();
        let package_path = root.join("packages-local");
        let package_cache_path = root.join("packages-cache");
        fs::create_dir_all(&package_path).unwrap();
        fs::create_dir_all(&package_cache_path).unwrap();

        let root_c = CString::new(root.to_string_lossy().as_bytes()).unwrap();
        let package_c = CString::new(package_path.to_string_lossy().as_bytes()).unwrap();
        let cache_c = CString::new(package_cache_path.to_string_lossy().as_bytes()).unwrap();

        // The overlaid main wins over the on-disk one (HTML keeps text literal).
        let main_c = CString::new("main.typ").unwrap();
        let overlay = serde_json::json!([
            { "path": "main.typ", "data_base64": BASE64.encode("= Overlay") },
        ])
        .to_string();
        let overlay_c = CString::new(overlay).unwrap();
        let html = compile_html_response(
            root_c.as_ptr(),
            main_c.as_ptr(),
            package_c.as_ptr(),
            cache_c.as_ptr(),
            overlay_c.as_ptr(),
        )
        .unwrap();
        assert!(html.ok, "{:?}", html.message);
        let html_output = html.html.unwrap();
        assert!(html_output.contains("Overlay"));
        assert!(!html_output.contains("Disk"));

        // A main that exists only in memory still compiles, and files it
        // references that are NOT overlaid fall through to the real folder.
        let virtual_c = CString::new("draft.typ").unwrap();
        let overlay = serde_json::json!([
            { "path": "/draft.typ", "data_base64": BASE64.encode("#image(\"Figures/dot.svg\")") },
        ])
        .to_string();
        let overlay_c = CString::new(overlay).unwrap();
        let pdf = compile_pdf_response(
            root_c.as_ptr(),
            virtual_c.as_ptr(),
            package_c.as_ptr(),
            cache_c.as_ptr(),
            overlay_c.as_ptr(),
        )
        .unwrap();
        assert!(pdf.ok, "{:?}", pdf.message);
        assert!(pdf.pdf_base64.unwrap().len() > 100);

        // A malformed overlay is refused outright rather than ignored.
        let bad_c = CString::new("not json").unwrap();
        assert!(
            compile_html_response(
                root_c.as_ptr(),
                main_c.as_ptr(),
                package_c.as_ptr(),
                cache_c.as_ptr(),
                bad_c.as_ptr(),
            )
            .is_err()
        );

        fs::remove_dir_all(&root).ok();
    }

    fn test_workspace(name: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        std::env::temp_dir().join(format!("typeset-{name}-{}-{nanos}", std::process::id()))
    }

    /// An embedded DejaVu face with its name records patched to a family that
    /// cannot exist among embedded or system fonts, so tests can prove a font
    /// was resolved from the project rather than anywhere else.
    fn patched_project_font() -> Vec<u8> {
        for data in typst_assets::fonts() {
            let Some(font) = Font::iter(Bytes::new(data)).next() else {
                continue;
            };
            if font.info().family == "DejaVu Sans Mono" {
                let mut patched = data.to_vec();
                patch_bytes(&mut patched, b"DejaVu", b"XejaVu");
                patch_bytes(&mut patched, b"\0D\0e\0j\0a\0V\0u", b"\0X\0e\0j\0a\0V\0u");
                let renamed = Font::new(Bytes::new(patched.clone()), 0)
                    .expect("patched font must still parse");
                assert_eq!(renamed.info().family, "XejaVu Sans Mono");
                return patched;
            }
        }
        panic!("embedded DejaVu Sans Mono not found");
    }

    fn patch_bytes(haystack: &mut [u8], needle: &[u8], replacement: &[u8]) {
        assert_eq!(needle.len(), replacement.len());
        let mut index = 0;
        while index + needle.len() <= haystack.len() {
            if &haystack[index..index + needle.len()] == needle {
                haystack[index..index + needle.len()].copy_from_slice(replacement);
                index += needle.len();
            } else {
                index += 1;
            }
        }
    }

    #[test]
    fn project_fonts_extend_the_render_book() {
        let root = test_workspace("project-fonts");
        fs::create_dir_all(root.join("fonts")).unwrap();
        fs::write(root.join("fonts/custom.ttf"), patched_project_font()).unwrap();

        let fonts = fonts_for_root(&root);
        let WorldFonts::Merged(merged) = &fonts else {
            panic!("project fonts were not merged into the book");
        };
        let index = merged
            .book
            .select("xejavu sans mono", typst::text::FontVariant::default())
            .expect("project font family missing from the merged book");
        assert!(index >= merged.base_len);
        assert_eq!(
            fonts.font(index).expect("project font failed to load").info().family,
            "XejaVu Sans Mono"
        );

        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn fontless_project_uses_the_shared_store() {
        let root = test_workspace("fontless-project");
        fs::create_dir_all(&root).unwrap();
        fs::write(root.join("main.typ"), "Hello").unwrap();

        assert!(matches!(fonts_for_root(&root), WorldFonts::Shared(_)));

        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn project_font_store_is_reused_across_workspace_rebuilds() {
        // Every compile materializes the package into a fresh directory; the
        // merged store (and its lazily-computed book hash) must carry over on
        // content alone or the incremental compilation cache would reset.
        let font = patched_project_font();
        let root_a = test_workspace("font-reuse-a");
        let root_b = test_workspace("font-reuse-b");
        for root in [&root_a, &root_b] {
            fs::create_dir_all(root).unwrap();
            fs::write(root.join("custom.ttf"), &font).unwrap();
        }

        let _base = lock(&SHARED_STORE_IDENTITY);
        let (WorldFonts::Merged(first), WorldFonts::Merged(second)) =
            (fonts_for_root(&root_a), fonts_for_root(&root_b))
        else {
            panic!("project fonts were not merged into the book");
        };
        assert!(Arc::ptr_eq(&first, &second));
        drop(_base);

        let _ = fs::remove_dir_all(root_a);
        let _ = fs::remove_dir_all(root_b);
    }

    #[test]
    fn compile_resolves_project_fonts() {
        let root = test_workspace("project-font-compile");
        fs::create_dir_all(root.join("fonts")).unwrap();
        fs::write(root.join("fonts/custom.ttf"), patched_project_font()).unwrap();
        fs::write(
            root.join("main.typ"),
            "#set text(font: \"XejaVu Sans Mono\")\nHello",
        )
        .unwrap();

        // An unresolved family would surface as an "unknown font family"
        // warning; a clean compile proves the project font was used.
        let Ok((_world, document, warnings)) =
            compile_paged_document(root.to_str().unwrap(), "main.typ", "", "", HashMap::new())
        else {
            panic!("compile failed");
        };
        assert_eq!(document.pages().len(), 1);
        assert!(
            warnings.is_empty(),
            "expected no warnings, got: {:?}",
            warnings.iter().map(|warning| warning.message.as_str()).collect::<Vec<_>>()
        );

        let _ = fs::remove_dir_all(root);
    }

    /// Discards outline commands; only whether a glyph has an outline matters.
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "visionos"))]
    struct NoOutline;

    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "visionos"))]
    impl ttf_parser::OutlineBuilder for NoOutline {
        fn move_to(&mut self, _: f32, _: f32) {}
        fn line_to(&mut self, _: f32, _: f32) {}
        fn quad_to(&mut self, _: f32, _: f32, _: f32, _: f32) {}
        fn curve_to(&mut self, _: f32, _: f32, _: f32, _: f32, _: f32, _: f32) {}
        fn close(&mut self) {}
    }

    /// The text of every visible cluster in `frame` that draws as a box or as
    /// nothing: `.notdef` (glyph 0, when no font covers a character), any
    /// glyph from macOS's LastResort (all placeholders), or no glyph with an
    /// outline, bitmap, or SVG Typst can draw. Judged per cluster because
    /// shaping some scripts (Khmer vowel signs, say) leaves an empty glyph
    /// beside the ones that draw.
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "visionos"))]
    fn collect_undrawn(frame: &Frame, undrawn: &mut Vec<String>) {
        for (_, item) in frame.items() {
            match item {
                FrameItem::Group(group) => collect_undrawn(&group.frame, undrawn),
                FrameItem::Text(text) => {
                    let ttf = text.font.ttf();
                    let mut clusters: Vec<(std::ops::Range<usize>, bool)> = Vec::new();
                    for glyph in &text.glyphs {
                        let id = ttf_parser::GlyphId(glyph.id);
                        let drawn = glyph.id != 0
                            && !text.font.info().is_last_resort()
                            && (ttf.outline_glyph(id, &mut NoOutline).is_some()
                                || ttf.glyph_raster_image(id, u16::MAX).is_some()
                                || ttf.glyph_svg_image(id).is_some());
                        match clusters.last_mut() {
                            Some((range, any_drawn)) if *range == glyph.range() => {
                                *any_drawn |= drawn;
                            }
                            _ => clusters.push((glyph.range(), drawn)),
                        }
                    }
                    for (range, drawn) in clusters {
                        let content = &text.text[range];
                        if !drawn && !content.trim().is_empty() {
                            undrawn.push(content.to_string());
                        }
                    }
                }
                _ => {}
            }
        }
    }

    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "visionos"))]
    #[test]
    fn system_fonts_render_text_beyond_the_embedded_fonts() {
        // Regression: on iOS every CJK character rendered as tofu, because
        // the embedded fonts cover none and no system font reached the book.
        // Also covers what fixing that uncovered: PingFang (asked for by name
        // here) must not draw as blanks, and on macOS Korean must not fall to
        // LastResort's boxes.
        let root = test_workspace("system-font-text");
        fs::create_dir_all(&root).unwrap();
        fs::write(
            root.join("main.typ"),
            "繁體中文：臺灣的例子。日本語のかな。한국어 문장。ภาษาไทย 😀\n\n\
             #text(font: \"蘋方-繁\")[繁體中文]\n\n\
             #text(lang: \"fa\")[فارسی: سلام دنیا، پژوهش ۱۲۳]",
        )
        .unwrap();

        let Ok((_world, document, _warnings)) =
            compile_paged_document(root.to_str().unwrap(), "main.typ", "", "", HashMap::new())
        else {
            panic!("compile failed");
        };
        let mut undrawn = Vec::new();
        for page in document.pages() {
            collect_undrawn(&page.frame, &mut undrawn);
        }
        assert!(
            undrawn.is_empty(),
            "characters that don't draw: {undrawn:?}"
        );

        let _ = fs::remove_dir_all(root);
    }

    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "visionos"))]
    #[test]
    fn core_text_fonts_leave_out_hidden_faces() {
        // GeezaPro.ttc holds the public Geeza Pro faces alongside Apple's
        // private `.Geeza Pro Interface` cut, which Typst would list (minus
        // the dot) as a family of its own.
        let faces = core_text_fonts::unscanned_faces(&[]);
        let mut book = FontBook::new();
        for (_, info) in faces {
            book.push(info);
        }
        assert!(book.contains_family("geeza pro"));
        assert!(!book.contains_family("geeza pro interface"));
    }

    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "visionos"))]
    #[test]
    fn core_text_fonts_leave_out_fonts_the_app_bundles() {
        use core_foundation::base::TCFType;
        use core_foundation::url::{CFURL, CFURLRef};

        #[link(name = "CoreText", kind = "framework")]
        unsafe extern "C" {
            fn CTFontManagerRegisterFontsForURL(
                url: CFURLRef,
                scope: u32,
                error: *mut *const std::ffi::c_void,
            ) -> bool;
            fn CTFontManagerUnregisterFontsForURL(
                url: CFURLRef,
                scope: u32,
                error: *mut *const std::ffi::c_void,
            ) -> bool;
        }
        // `kCTFontManagerScopeProcess`, how the editor's Fira Code is
        // registered (by `UIAppFonts` on iOS, explicitly on macOS).
        const PROCESS_SCOPE: u32 = 1;

        let root = test_workspace("app-bundled-font");
        let resources = root.join("Editor.app/Contents/Resources");
        fs::create_dir_all(&resources).unwrap();
        fs::write(resources.join("editor.ttf"), patched_project_font()).unwrap();
        let path = resources.join("editor.ttf").canonicalize().unwrap();
        let url = CFURL::from_path(&path, false).unwrap();

        // SAFETY: `url` is a live file URL, and no error is requested back.
        let registered = unsafe {
            CTFontManagerRegisterFontsForURL(
                url.as_concrete_TypeRef(),
                PROCESS_SCOPE,
                std::ptr::null_mut(),
            )
        };
        assert!(registered);
        let listed = core_text_fonts::listed_font_files();
        // SAFETY: as above.
        unsafe {
            CTFontManagerUnregisterFontsForURL(
                url.as_concrete_TypeRef(),
                PROCESS_SCOPE,
                std::ptr::null_mut(),
            );
        }

        assert!(!listed.is_empty());
        assert!(
            listed
                .iter()
                .all(|file| file.canonicalize().ok().as_ref() != Some(&path)),
            "a font from inside an app bundle was listed"
        );

        let _ = fs::remove_dir_all(root);
    }

    /// Throws every contour away: we only ask whether a glyph has one.
    #[derive(Default)]
    struct DiscardOutline;

    impl ttf_parser::OutlineBuilder for DiscardOutline {
        fn move_to(&mut self, _: f32, _: f32) {}
        fn line_to(&mut self, _: f32, _: f32) {}
        fn quad_to(&mut self, _: f32, _: f32, _: f32, _: f32) {}
        fn curve_to(&mut self, _: f32, _: f32, _: f32, _: f32, _: f32, _: f32) {}
        fn close(&mut self) {}
    }

    /// The app's bundled fonts, as they sit in the repository. The built app
    /// hands the compiler the copy inside `TypesetCore.framework`.
    fn bundled_fonts_directory() -> PathBuf {
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../Resources/Fonts/NotoCJK")
    }

    #[test]
    fn bundled_fonts_are_the_chinese_families_only() {
        let faces = bundled_fonts::faces(&bundled_fonts_directory());
        assert!(!faces.is_empty(), "no bundled fonts were found");

        // Simplified first: Typst's fallback can't see the text's language, so
        // whichever comes first decides what shared characters look like.
        let families: Vec<&str> =
            faces.iter().map(|(_, info)| info.family.as_str()).collect();
        assert_eq!(
            families.iter().position(|family| *family == "Noto Sans CJK SC"),
            Some(0)
        );
        for family in ["Noto Sans CJK TC", "Noto Sans Mono CJK SC", "Noto Sans Mono CJK TC"] {
            assert!(families.contains(&family), "{family} is missing");
        }
        // Leaving Japanese and Korean text to the system fonts.
        for family in ["Noto Sans CJK JP", "Noto Sans CJK KR", "Noto Sans CJK HK"] {
            assert!(!families.contains(&family), "{family} should not be bundled");
        }

        // Both weights, and every face loads and has outlines we can draw —
        // the trap PingFang falls into (see `core_text_fonts`).
        for (font, info) in &faces {
            assert!(
                info.flags.contains(typst::text::FontFlags::SUPPLEMENTARY),
                "{} would outrank the system's fonts",
                info.family
            );
            let font = font.load().expect("a bundled face failed to load");
            let face = ttf_parser::Face::parse(font.data(), font.index())
                .expect("a bundled face failed to parse");
            for c in "汉语说让".chars() {
                let id = face.glyph_index(c).expect("missing glyph");
                assert!(
                    face.outline_glyph(id, &mut DiscardOutline).is_some(),
                    "{c} has no outline in {}",
                    info.family
                );
            }
        }
        let weights: HashSet<u16> = faces
            .iter()
            .filter(|(_, info)| info.family == "Noto Sans CJK SC")
            .map(|(_, info)| info.variant.weight.to_number())
            .collect();
        assert_eq!(weights, HashSet::from([400, 700]));
    }

    #[test]
    fn bundled_fonts_draw_the_chinese_no_system_font_has() {
        // Regression: no font on iOS covers the simplified-only characters —
        // Chinese text there fell back to Japanese fonts, which don't have
        // them — so "汉语说让" was tofu no matter how many system fonts we found.
        let store = discover_fonts(Some(&bundled_fonts_directory()));
        let book = store.book();
        let variant = typst::text::FontVariant::default();
        // Fallback scores candidates by how close they are to the text font,
        // which for an unstyled document is the first embedded one.
        let like = book
            .select("libertinus serif", variant)
            .and_then(|index| book.info(index))
            .expect("the embedded text font is missing")
            .clone();

        let index = book
            .select_fallback(Some(&like), variant, "汉语说让")
            .expect("nothing covers simplified Chinese");
        let font = store.font(index).expect("the chosen font failed to load");
        for c in "汉语说让".chars() {
            assert!(
                font.info().coverage.contains(c as u32),
                "the chosen font ({}) doesn't cover {c}",
                font.info().family
            );
        }

        // macOS has real Chinese fonts of its own (Songti SC and the rest) and
        // keeps preferring them; iOS has none, so it lands on the bundled one.
        #[cfg(target_os = "ios")]
        assert_eq!(font.info().family, "Noto Sans CJK SC");

        // Japanese and Korean stay with the system's fonts on both platforms,
        // even though these faces cover kana and hangul as well and would win
        // the family-name tie-break: that's what `SUPPLEMENTARY` is for.
        for text in ["ひらがな", "한국어"] {
            let index = book
                .select_fallback(Some(&like), variant, text)
                .expect("nothing covers this text");
            let family = &book.info(index).unwrap().family;
            assert!(
                !family.starts_with("Noto Sans"),
                "{text} fell back to the bundled {family}"
            );
        }
    }


    /// The text of every run in `frame`, one entry per font switch.
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "visionos"))]
    fn collect_runs(frame: &Frame, runs: &mut Vec<String>) {
        for (_, item) in frame.items() {
            match item {
                FrameItem::Group(group) => collect_runs(&group.frame, runs),
                FrameItem::Text(text) => runs.push(text.text.to_string()),
                _ => {}
            }
        }
    }

    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "visionos"))]
    #[test]
    fn farsi_words_are_shaped_in_one_font_each() {
        // Regression: Arabic letters join only within a single font's run, so a
        // word split across fonts is drawn as detached isolated forms. Fallback
        // used to pick the font whose family name was shortest among those
        // covering a word's first letter — "Muna" on macOS, which lacks the
        // Persian letters — and "دنیا" came out as "دن" + "ی" + "ا".
        const WORDS: [&str; 7] =
            ["سلام", "دنیا،", "پژوهش", "می\u{200c}رود", "کتاب", "گچ", "۱۲۳"];

        let root = test_workspace("farsi-joining");
        fs::create_dir_all(&root).unwrap();
        fs::write(
            root.join("main.typ"),
            format!("#text(lang: \"fa\")[{}]", WORDS.join(" ")),
        )
        .unwrap();

        let Ok((_world, document, _warnings)) =
            compile_paged_document(root.to_str().unwrap(), "main.typ", "", "", HashMap::new())
        else {
            panic!("compile failed");
        };
        let mut runs = Vec::new();
        for page in document.pages() {
            collect_runs(&page.frame, &mut runs);
        }

        // Every run holds whole words: a fragment of one (say "دن") would mean
        // the rest of that word was shaped separately, in some other font.
        let split: Vec<&str> = runs
            .iter()
            .flat_map(|run| run.split_whitespace())
            .filter(|piece| !WORDS.contains(piece))
            .collect();
        assert!(split.is_empty(), "words split across fonts: {split:?}");

        let _ = fs::remove_dir_all(root);
    }

    /// Every run in `frame` as its font family, text and glyph count.
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "visionos"))]
    fn collect_shaped_runs(frame: &Frame, runs: &mut Vec<(String, String, usize)>) {
        for (_, item) in frame.items() {
            match item {
                FrameItem::Group(group) => collect_shaped_runs(&group.frame, runs),
                FrameItem::Text(text) => runs.push((
                    text.font.info().family.clone(),
                    text.text.to_string(),
                    text.glyphs.len(),
                )),
                _ => {}
            }
        }
    }

    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "visionos"))]
    #[test]
    fn devanagari_conjuncts_and_matras_are_formed() {
        // Devanagari needs the font's own shaping rules to tie consonants into
        // conjuncts and hang the matras off them; a font that merely covers the
        // codepoints draws the letters side by side, viramas and all. Typst's
        // own New Computer Modern Math covers the block without shaping it, and
        // it used to win fallback for documents set in New Computer Modern,
        // because fallback rewards a shared family-name prefix.
        const WORDS: [&str; 5] =
            ["नमस्ते", "हिन्दी", "क्षत्रिय", "देवनागरी", "मुंबई"];

        for text_font in ["Libertinus Serif", "New Computer Modern"] {
            let root =
                test_workspace(&format!("devanagari-{}", text_font.replace(' ', "-")));
            fs::create_dir_all(&root).unwrap();
            fs::write(
                root.join("main.typ"),
                format!(
                    "#set text(font: \"{text_font}\")\n#text(lang: \"hi\")[{}]",
                    WORDS.join(" ")
                ),
            )
            .unwrap();

            let Ok((_world, document, _warnings)) =
                compile_paged_document(root.to_str().unwrap(), "main.typ", "", "", HashMap::new())
            else {
                panic!("compile failed");
            };
            let mut runs = Vec::new();
            for page in document.pages() {
                collect_shaped_runs(&page.frame, &mut runs);
            }

            for word in WORDS {
                let (family, text, glyphs) = runs
                    .iter()
                    .find(|(_, text, _)| text.trim() == word)
                    .unwrap_or_else(|| {
                        panic!("in {text_font}, {word} was not shaped as one run: {runs:?}")
                    });
                // A virama ties the consonants around it into one glyph, so
                // these words come out shorter than they are written. A font
                // without shaping rules returns one glyph per codepoint.
                if word.contains('\u{094d}') {
                    assert!(
                        *glyphs < text.chars().count(),
                        "in {text_font}, {word} was drawn as {glyphs} \
                         separate letters by {family}"
                    );
                }
            }

            let _ = fs::remove_dir_all(root);
        }
    }

    /// Held by tests that compare stores by identity, so the one test that
    /// replaces the shared store can't do it in the middle of another.
    static SHARED_STORE_IDENTITY: Mutex<()> = Mutex::new(());

    /// Reads a response string the way Swift does, and frees it.
    fn take_response(pointer: *mut c_char) -> serde_json::Value {
        assert!(!pointer.is_null());
        let json = unsafe { CStr::from_ptr(pointer) }.to_str().unwrap().to_string();
        typeset_lang_string_free(pointer);
        serde_json::from_str(&json).unwrap()
    }

    #[test]
    fn a_panicking_session_request_is_an_error_response() {
        let session = typeset_lang_session_create();
        let response = take_response(with_session(session, |_| panic!("boom")));
        assert_eq!(response["ok"], false);
        assert!(response["message"].as_str().unwrap().contains("boom"));

        // The session is still usable afterwards.
        let path = CString::new("main.typ").unwrap();
        let text = CString::new("= Title").unwrap();
        let response =
            take_response(typeset_lang_update_file(session, path.as_ptr(), text.as_ptr()));
        assert_eq!(response["ok"], true);
        typeset_lang_session_destroy(session);
    }

    #[test]
    fn a_panicking_compile_is_a_render_error_response() {
        let response = take_response(render_response(|| panic!("{}", String::from("kaboom"))));
        assert_eq!(response["ok"], false);
        assert!(response["message"].as_str().unwrap().contains("kaboom"));
        assert!(response["pages"].as_array().unwrap().is_empty());

        let response = take_response(status_response(|| panic!("status boom")));
        assert_eq!(response["ok"], false);
    }

    #[test]
    fn a_lock_poisoned_by_a_contained_panic_still_opens() {
        let mutex = Mutex::new(1);
        let result: Result<(), String> = contain_panic(|| {
            let _guard = mutex.lock().unwrap();
            panic!("poison");
        });
        assert!(result.is_err());
        assert!(mutex.is_poisoned());
        assert_eq!(*lock(&mutex), 1);
    }

    #[test]
    fn warming_fonts_builds_the_shared_store() {
        let response = take_response(typeset_typst_warm_fonts());
        assert_eq!(response["ok"], true);
        // The embedded fonts are in any store, whatever the system has.
        assert!(shared_render_fonts().book().contains_family("libertinus serif"));
    }

    #[test]
    fn a_bundled_directory_set_after_the_store_was_built_still_takes_effect() {
        // A completion reaching the fonts before Swift has named the
        // directory: the store is built without it.
        let _base = lock(&SHARED_STORE_IDENTITY);
        let before = shared_render_fonts();

        let directory = CString::new(bundled_fonts_directory().to_str().unwrap()).unwrap();
        let response =
            take_response(typeset_typst_set_bundled_font_directory(directory.as_ptr()));
        assert_eq!(response["ok"], true);

        let (after, len) = shared_render_fonts_and_len();
        assert!(!std::ptr::eq(before, after), "the store was not rebuilt");
        assert!(after.book().contains_family("noto sans cjk sc"));
        assert!(after.book().info(len - 1).is_some());
        assert!(after.book().info(len).is_none());

        // And only once: the same directory again reuses the store.
        let response =
            take_response(typeset_typst_set_bundled_font_directory(directory.as_ptr()));
        assert_eq!(response["ok"], true);
        assert!(std::ptr::eq(after, shared_render_fonts()));
    }

    /// A downloader that answers with `body`, then either ends or goes quiet.
    struct ScriptedDownloader {
        body: Vec<u8>,
        stall: bool,
    }

    struct ScriptedBody {
        body: std::io::Cursor<Vec<u8>>,
        stall: bool,
    }

    impl std::io::Read for ScriptedBody {
        fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
            let count = self.body.read(buffer)?;
            if count == 0 && self.stall {
                std::thread::sleep(std::time::Duration::from_secs(5));
            }
            Ok(count)
        }
    }

    impl Downloader for ScriptedDownloader {
        fn stream(
            &self,
            _: &dyn std::any::Any,
            _: &str,
        ) -> std::io::Result<(Option<usize>, Box<dyn std::io::Read>)> {
            Ok((
                Some(self.body.len()),
                Box::new(ScriptedBody {
                    body: std::io::Cursor::new(self.body.clone()),
                    stall: self.stall,
                }),
            ))
        }
    }

    #[test]
    fn a_download_that_keeps_moving_arrives_whole() {
        let body: Vec<u8> = (0..200_000u32).map(|value| value as u8).collect();
        let downloader =
            StallGuardedDownloader::new(ScriptedDownloader { body: body.clone(), stall: false });
        assert_eq!(downloader.download(&(), "https://example.invalid/").unwrap(), body);
    }

    #[test]
    fn a_stalled_download_fails_instead_of_hanging() {
        let mut downloader = StallGuardedDownloader::new(ScriptedDownloader {
            body: vec![1, 2, 3],
            stall: true,
        });
        downloader.stall_timeout = std::time::Duration::from_millis(100);
        let error = downloader.download(&(), "https://example.invalid/").unwrap_err();
        assert_eq!(error.kind(), std::io::ErrorKind::TimedOut);
    }
}
