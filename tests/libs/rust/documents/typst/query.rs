use core::assert_matches;
use core::panic::Location;
use core::sync::atomic::{AtomicUsize, Ordering};

use rasm_typst::compilation::{Expression, compile, inputs, query, selector};
use rasm_typst::files::Storage;
use rasm_typst::{Change, Project, TypstError, fonts};
use rstest::rstest;
use serde::{Deserialize, Serialize};
use typst::diag::{FileError, FileResult, Severity};
use typst::foundations::{Bytes, Context, Deprecation, Scope, Value};
use typst::introspection::DocumentPosition;
use typst::syntax::{FileId, Side, Source, SyntaxMode, VirtualPath};
use typst::{Features, Library, LibraryExt as _, World as _, WorldExt as _};
use typst_bundle::{Bundle, BundleOptions};
use typst_ide::{CompletionKind, Definition, IdeWorld};
use typst_layout::PagedDocument;
use typstyle_core::Typstyle;
use validated::Validated;

use crate::errors::Failure;
use crate::fixture::{file_id, project, project_at, tempdir};

// --- [FIXTURES] ------------------------------------------------------------------------

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
enum Mode {
    Draft,
    Issued { revision: u32 },
}

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
struct Payload {
    tag: String,
    values: Vec<i64>,
    active: bool,
    wide: (u64, i128, u128),
    mode: Mode,
}

#[derive(Debug, Deserialize)]
struct StrictNumber {
    #[serde(rename = "count")]
    _count: i64,
}

#[derive(Debug, Eq, PartialEq, Deserialize)]
struct QueriedHeading {
    func: String,
    depth: i64,
}

struct ChangingFiles {
    main: FileId,
    asset: FileId,
    initial: &'static str,
    asset_reads: AtomicUsize,
    source_reads: AtomicUsize,
}

impl Storage for ChangingFiles {
    fn source(&self, id: FileId) -> FileResult<Source> {
        (id == self.main).ok_or(FileError::NotSource)?;
        let text = match self.source_reads.fetch_add(1, Ordering::Relaxed) {
            0 => self.initial,
            _ => "Changed edition",
        };
        Ok(Source::new(id, text.to_owned()))
    }

    fn file(&self, id: FileId) -> FileResult<Bytes> {
        match id {
            id if id == self.main => Ok(Bytes::from_string(format!("\u{feff}{}", self.initial))),
            id if id == self.asset => Ok(Bytes::from_string(match self.asset_reads.fetch_add(1, Ordering::Relaxed) {
                0 => "original asset",
                _ => "edited asset",
            })),
            _ => Err(FileError::NotFound(id.vpath().get_without_slash().into())),
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

#[test]
fn retained_world_preserves_the_source_and_raw_bytes_read_by_the_compiler() -> Result<(), Failure> {
    let main = file_id("retained.typ")?;
    let asset = file_id("asset.txt")?;
    let initial = "= Café original\n#metadata(read(\"asset.txt\")) <asset>";
    let files = ChangingFiles { main, asset, initial, asset_reads: AtomicUsize::default(), source_reads: AtomicUsize::default() };
    let project = Project::from_library(Library::default(), fonts::embedded(), files, main, "2026-05-01T00:00Z[UTC]".parse()?);
    let compiled = project.compile::<PagedDocument>()?;
    let heading = compiled.select("heading")?.next().ok_or(Location::caller())?;
    let payload = compiled.query::<String>("<asset>").ok()?;
    assert_matches!(&payload, deref!([item]) if item.value == "original asset");
    assert_eq!(compiled.world.source(main)?.text(), initial);
    assert_eq!(compiled.world.range(heading.span).and_then(|range| initial.get(range)), Some("= Café original"));
    assert_eq!(compiled.world.file(main)?.as_str().ok(), Some(format!("\u{feff}{initial}").as_str()));
    assert_eq!(compiled.world.file(asset)?.as_slice(), b"original asset");
    Ok(())
}

#[test]
fn evaluate_resolves_document_state_with_typed_locals_and_expression_diagnostics() -> Result<(), Failure> {
    let document = project("#metadata(42) <item>")?.compile::<PagedDocument>()?;
    let mut scope = Scope::new();
    scope.define("adjustment", 11_i64).deprecated(Deprecation::new());
    let result = document.evaluate(Expression { text: "query(<item>).first().value + adjustment", scope: Some(scope), .. })?;
    assert_matches!(result.value, Value::Int(53));
    assert_matches!(result.warnings.as_slice(), [warning] if warning.severity == Severity::Warning
        && warning.location.as_ref().is_some_and(|point| point.start.line == 0 && point.file == "<expression>"));
    let markup = document.evaluate(Expression { text: "*Measured* #query(<item>).first().value", mode: SyntaxMode::Markup, .. })?;
    assert_matches!(markup.value, Value::Content(body) if body.plain_text().contains("Measured 42"));
    assert_matches!(document.evaluate("let x = \"🧭\"; missing"),
        Err(TypstError::Diagnostics { diagnostics, .. }) if diagnostics.first().and_then(|diagnostic| diagnostic.location.as_ref())
            .is_some_and(|point| (point.start.utf8, point.start.utf16, point.start.utf32) == (16, 14, 13)));
    Ok(())
}

#[test]
fn source_navigation_resolves_multibyte_definition_after_the_next_revision_fails() -> Result<(), Failure> {
    let text = "#let message = [Hello]\nCafé — #message";
    let base = Project::from_source(VirtualPath::new("note.typ")?, text, "2026-05-01T00:00Z[UTC]".parse()?);
    let previous = base.compile::<PagedDocument>()?;
    let mut project = base.editor();
    let id = project.main;
    project.edit(id, |source| source.replace("#include \"missing.typ\""))?;
    let failed = match project.compile::<PagedDocument>() {
        Err(TypstError::Diagnostics { world: Some(world), .. }) => Ok(world),
        Err(error) => Err(error.into()),
        Ok(_) => Err(Failure::from(Location::caller())),
    }?;
    let missing = file_id("missing.typ")?;
    assert!(failed.files.ids().any(|dependency| dependency == missing));
    assert_matches!(failed.source(missing), Err(FileError::NotFound(_)));
    project.revise([Change::Write { file: missing, bytes: Some(Bytes::from_string("New file")) }])?;
    let repaired = project.compile::<PagedDocument>()?;
    assert_eq!(repaired.world.file(missing)?.as_slice(), b"New file");
    assert_matches!(failed.file(missing), Err(FileError::NotFound(_)));
    let source = previous.world.source(id)?;
    let cursor = source.lines().utf16_to_byte(text.encode_utf16().count()).ok_or(Location::caller())?;
    let definition = typst_ide::definition(&previous.world, Some(&previous.output), &source, cursor, Side::Before);
    assert_matches!(definition, Some(Definition::Span(span)) if previous.world.range(span).and_then(|range| text.get(range)) == Some("message"));
    assert_eq!(base.source(id)?.text(), text);
    assert!(IdeWorld::files(&project).contains(&id));
    assert_eq!(previous.world.upcast().source(id)?.text(), text);
    Ok(())
}

#[test]
fn revisions_commit_all_files_and_never_split_a_surrogate() -> Result<(), Failure> {
    let mut editor = project("\u{feff}A🧭 east")?.into_editor();
    let id = editor.main;
    let chapter = file_id("chapter.typ")?;
    let asset = file_id("asset.bin")?;
    let write = Change::Write { file: asset, bytes: Some(Bytes::new([0xFF])) };
    let moved = Change::Move { from: id, to: chapter };
    let replace = |file, range, text: &'static str| Change::Replace { file, range, text: text.into() };
    let failed = editor.revise([write.clone(), replace(id, 0..1, "B"), moved.clone(), replace(chapter, 2..3, "▲")]);
    assert_matches!(failed, Err(TypstError::Utf16Range { file, range }) if file == chapter && range == (2..3));
    assert_eq!(editor.main, id);
    assert_eq!(editor.source(id)?.text(), "A🧭 east");
    assert_matches!(editor.file(asset), Err(FileError::NotFound(_)));
    assert_matches!(editor.file(chapter), Err(FileError::NotFound(_)));
    editor.revise([write, moved, replace(chapter, 1..3, "→"), replace(chapter, 3..7, "west")])?;
    let source = editor.source(chapter)?;
    assert_eq!(editor.main, chapter);
    assert_eq!(source.id(), chapter);
    assert_eq!(source.root().span().id(), Some(chapter));
    assert_eq!(editor.file(chapter)?.as_str().ok(), Some("\u{feff}A→ west"));
    assert_eq!(editor.file(asset)?.as_slice(), [0xFF]);
    assert_matches!(editor.file(id), Err(FileError::NotFound(_)));
    Ok(())
}

#[test]
fn formatting_returns_one_utf16_edit_for_a_syntax_range_in_an_incomplete_draft() -> Result<(), Failure> {
    let source = "🧭\r\n#let a=1+2\r\n#let b = (";
    let mut editor = project(source)?.into_editor();
    let file = editor.main;
    let style = Typstyle::default();
    let change = editor.format_utf16(file, Some(5..14), &style)?.ok_or(Location::caller())?;
    assert_eq!(change, Change::Replace { file, range: 10..13, text: " = 1 + ".into() });
    assert_eq!(editor.source(file)?.text(), source);
    editor.revise([change])?;
    assert_eq!(editor.source(file)?.text(), "🧭\r\n#let a = 1 + 2\r\n#let b = (");
    assert_eq!(editor.format_utf16(file, Some(5..18), &style)?, None);
    assert_matches!(editor.format_utf16(file, Some(1..5), &style), Err(TypstError::Utf16Range { .. }));
    assert_matches!(editor.format_utf16(file, None, &style), Err(TypstError::Format { .. }));
    Ok(())
}

#[test]
fn selection_uses_all_painted_occurrences_in_the_original_source() -> Result<(), Failure> {
    let project = project("#let word = [café]\n#word\n#pagebreak()\n#rotate(20deg, word)")?;
    let document = project.compile::<PagedDocument>()?;
    let source = document.world.source(project.main)?;
    let start = source.text().find('é').ok_or(Location::caller())?;
    let range = start..start + 'é'.len_utf8();
    let index = document.text_index();
    let clusters = index.source(project.main, range.clone()).collect::<Vec<_>>();
    itertools::assert_equal(index.search("café").filter_map(|hit| hit.clusters().next().map(|cluster| cluster.page.get())), [1, 2]);
    itertools::assert_equal(clusters.iter().map(|cluster| cluster.page.get()), [1, 2]);
    assert!(clusters.iter().all(|cluster| cluster.source.as_ref().is_some_and(|location| location.bytes == range && location.exact)));
    assert_matches!(&clusters, deref!([first, second]) if first.quad[0].y == first.quad[1].y && second.quad[0].y != second.quad[1].y);
    Ok(())
}

#[test]
fn disjoint_edits_preserve_the_live_parse_tree_and_exact_file_bytes() -> Result<(), Failure> {
    let original = "\u{feff}= Before\n\n= Middle\n\n= After";
    let base = project(original)?;
    let id = base.main;
    let mut editor = base.into_editor();
    let tree = editor.edit(id, |source| {
        source.edit(2..8, "🧭");
        let end = source.text().len();
        source.edit(end - 5..end, "Fin");
        source.clone()
    })?;
    let document = editor.compile::<PagedDocument>()?;
    assert!(core::ptr::eq(tree.root(), document.world.source(id)?.root()));
    assert_eq!(document.world.file(id)?.as_str().ok(), Some("\u{feff}= 🧭\n\n= Middle\n\n= Fin"));
    let refreshed = "= Refreshed by the host";
    editor.revise_files(|files| files.overlay.extend([(id, Bytes::from_string(refreshed))]));
    assert_eq!(editor.source(id)?.text(), tree.text());
    editor.revise([Change::Revert(id)])?;
    assert_eq!(editor.source(id)?.text(), refreshed);
    assert_eq!(document.world.source(id)?.text(), tree.text());
    Ok(())
}

#[test]
fn first_label_uses_document_order_and_keeps_placement_during_native_projection() -> Result<(), Failure> {
    let document = project("#metadata(12) <item>\n#pagebreak()\n#metadata(24) <item>")?.compile::<PagedDocument>()?;
    let label = selector(&document.world, "<item>")?;
    let first = document.first(&label).ok_or(Location::caller())?;
    let origin = (first.location, first.span);
    let payload = first.map(|content| content.unpack::<typst::introspection::MetadataElem>().map(|element| element.value));
    assert_matches!(payload.value, Ok(Value::Int(12)));
    assert_eq!((payload.location, payload.span), origin);
    assert_matches!(payload.position, Some(DocumentPosition::Paged(position)) if position.page.get() == 1);
    assert!(document.first(&selector(&document.world, "<missing>")?).is_none());
    Ok(())
}

#[test]
fn occurrence_context_resolves_counters_on_the_physical_page() -> Result<(), Failure> {
    let source = "#set heading(numbering: \"1.\")\n= First\n#metadata(1) <one>\n#pagebreak()\n= Second\n#metadata(2) <two>";
    let document = project(source)?.compile::<PagedDocument>()?;
    let positions = document
        .select("metadata")?
        .map(|element| {
            let location = element.location.ok_or(Location::caller())?;
            let result = document.evaluate(Expression { text: "here().page() * 10 + counter(heading).get().first()", context: Context::new(Some(location), None), .. })?;
            Ok(result.value)
        })
        .collect::<Result<Vec<_>, Failure>>()?;
    assert_matches!(&positions, deref!([Value::Int(11), Value::Int(22)]));
    Ok(())
}

#[test]
fn bundle_queries_return_physical_positions_and_the_actual_linked_html_destination() -> Result<(), Failure> {
    let source = r#"
#document("print.pdf")[= Sheet <sheet>]
#document("guide/index.html")[= Guide <guide>]
#document("index.html")[#link(<guide>)[Open]]
"#;
    let project = Project::from_source(VirtualPath::new("book.typ")?, source, "2026-05-01T00:00Z[UTC]".parse()?);
    let document = project.compile::<Bundle>()?;
    assert_matches!(document.evaluate("target()")?.value, Value::Str(target) if target.as_str() == "bundle");
    let sheet = document.select("<sheet>")?.next().ok_or(Location::caller())?;
    let mut guides = {
        let label = String::from("<guide>");
        document.select(&label)?
    };
    let guide = guides.next().ok_or(Location::caller())?;
    let target = |item| document.evaluate(Expression { text: "target()", context: Context::new(Some(item), None), .. }).map(|result| result.value);
    assert_matches!(target(sheet.location.ok_or(Location::caller())?)?, Value::Str(kind) if kind.as_str() == "paged");
    assert_matches!(target(guide.location.ok_or(Location::caller())?)?, Value::Str(kind) if kind.as_str() == "html");
    assert_matches!(sheet.position, Some(DocumentPosition::Paged(position)) if position.page.get() == 1);
    assert_eq!(sheet.path, Some(VirtualPath::new("print.pdf")?));
    assert_matches!(guide.position, Some(DocumentPosition::Html(_)));
    let path = guide.path.ok_or(Location::caller())?;
    let anchor = guide.anchor.ok_or(Location::caller())?;
    let files = document.bundle(&BundleOptions::default(), None).ok()?;
    let link = format!("{}#{}", path.get_without_slash(), anchor.as_str());
    assert!(files[&VirtualPath::new("index.html")?].as_str()?.contains(&link));
    assert!(files[&path].as_str()?.contains(&format!("id=\"{}\"", anchor.as_str())));
    Ok(())
}

#[rstest]
#[case::unit_variant(Mode::Draft)]
#[case::record_variant(Mode::Issued { revision: 7 })]
fn labelled_metadata_round_trips_input_records(#[case] mode: Mode) -> Result<(), Failure> {
    let source = "#metadata(sys.inputs) <payload>\n#metadata(42) <ignored>";
    let mut project = project(source)?;
    let payload = Payload { tag: "spec".to_owned(), values: vec![3, 1, 4], active: true, wide: (u64::MAX, -(1_i128 << 72) - 5, (1_u128 << 73) + 9), mode };
    project.set_inputs(inputs(&payload)?);
    let warned = compile::<PagedDocument>(&project)?;
    let items = query::<Payload>(&warned.output, &selector(&project, "<payload>")?).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(items.into_iter().map(|item| item.value).collect::<Vec<_>>(), [payload]);
    Ok(())
}

#[test]
fn query_preserves_binary_metadata_not_its_display_representation() -> Result<(), Failure> {
    let source = "#metadata(bytes((1, 2, 3, 255))) <raw>\n";
    let project = project_at("bytes.typ", source, Features::default())?;
    let output = compile::<PagedDocument>(&project)?.output;
    let matches = {
        let wanted = selector(&project, "<raw>")?;
        query::<Vec<u8>>(&output, &wanted)
    };
    let values = matches.map(|item| item.map(|item| item.value)).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(values, [[1_u8, 2, 3, 255]]);
    Ok(())
}

#[test]
fn query_accumulates_decode_failures_with_element_indices_and_field_path() -> Result<(), Failure> {
    let source = "#metadata((count: \"bad-0\")) <num>\n#metadata((count: 80)) <num>\n#metadata((count: false)) <num>\n";
    let project = project(source)?;
    let warned = compile::<PagedDocument>(&project)?;
    let wanted = selector(&project, "<num>")?;
    assert_matches!(
        query::<StrictNumber>(&warned.output, &wanted).collect::<Validated<Vec<_>, _>>(),
        Validated::Fail(errors) if matches!(errors.iter().as_slice(), [
            TypstError::Deserialize { element: first, source: first_path },
            TypstError::Deserialize { element: last, source: last_path },
        ] if first.value == 0 && last.value == 2
            && first.span.id() == Some(project.main) && last.span.id() == Some(project.main)
            && first.position.is_some() && last.position.is_some()
            && first_path.path().to_string() == "count" && last_path.path().to_string() == "count")
    );
    Ok(())
}

#[test]
fn query_decodes_content_fields_by_name_and_retains_document_order() -> Result<(), Failure> {
    let source = "= Section One\n== Subsection Two\n";
    let project = project(source)?;
    let warned = compile::<PagedDocument>(&project)?;
    let headings = query::<QueriedHeading>(&warned.output, &selector(&project, "heading")?).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(headings.into_iter().map(|item| item.value).collect::<Vec<_>>(), [QueriedHeading { func: "heading".into(), depth: 1 }, QueriedHeading { func: "heading".into(), depth: 2 }]);
    Ok(())
}

#[test]
fn autocomplete_uses_open_buffers_and_explicit_disk_and_package_catalogs() -> Result<(), Failure> {
    let directory = tempdir()?;
    fs_err::write(directory.path().join("main.typ"), "#include \"\"")?;
    fs_err::write(directory.path().join("on-disk.typ"), "Disk document")?;
    let mut editor = Project::open(directory.path(), VirtualPath::new("main.typ")?, "2026-05-01T00:00Z[UTC]".parse()?)?.into_editor();
    editor.revise([Change::Write { file: file_id("buffer.typ")?, bytes: Some(Bytes::from_string("Editor buffer")) }])?;
    let paths = editor.files.base.loader.siblings(editor.main).collect::<Vec<_>>();
    let packages = [("@local/shared:1.0.0".parse()?, Some("Shared layouts".into()))];
    let catalog = editor.with_catalog(&paths, &packages);
    let complete = |world: &dyn IdeWorld, source: &Source, kind| {
        let cursor = source.text().len().strict_sub(1);
        let (_, completions) = typst_ide::autocomplete(world, None::<&PagedDocument>, source, cursor, true).ok_or(Location::caller())?;
        Ok::<_, Failure>(completions.into_iter().filter(|item| item.kind == kind).map(|item| item.label).collect::<Vec<_>>())
    };
    let source = editor.source(editor.main)?;
    assert_eq!(complete(&editor, &source, CompletionKind::Path)?, ["\"buffer.typ\""]);
    assert_eq!(complete(&catalog, &source, CompletionKind::Path)?, ["\"buffer.typ\"", "\"on-disk.typ\""]);
    let import = Source::new(editor.main, "#import \"@\"".to_owned());
    assert_eq!(complete(&catalog, &import, CompletionKind::Package)?, ["\"@local/shared:1.0.0\""]);
    let disk = file_id("on-disk.typ")?;
    drop(catalog);
    editor.revise([Change::Write { file: disk, bytes: None }])?;
    assert_matches!(editor.source(disk), Err(FileError::NotFound(_)));
    assert_matches!(editor.file(disk), Err(FileError::NotFound(_)));
    assert_matches!(editor.edit(disk, |_| ()), Err(FileError::NotFound(_)));
    let masked = editor.with_catalog(&paths, &packages);
    assert_eq!(complete(&masked, &editor.source(editor.main)?, CompletionKind::Path)?, ["\"buffer.typ\""]);
    drop(masked);
    editor.revise([Change::Revert(disk)])?;
    assert_eq!(editor.source(disk)?.text(), "Disk document");
    Ok(())
}
