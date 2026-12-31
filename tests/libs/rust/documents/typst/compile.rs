use core::assert_matches;
use core::num::NonZero;
use core::pin::pin;
use std::collections::{HashMap, HashSet};
use std::rc::Rc;
use std::sync::Arc;

use futures::{StreamExt as _, stream};
use rasm_testing::fixtures::PNG_1X1;
use rasm_typst::compilation::{call, compile, inputs, query, selector};
use rasm_typst::diagnostics::{Coordinates, Diagnostic, Location, Revision, locations, report};
use rasm_typst::files::{Files, package_closure};
use rasm_typst::{Delivery, Project, TypstError, fonts};
use rayon::iter::{IntoParallelRefIterator as _, ParallelIterator as _};
use serde::{Deserialize, Serialize};
use typst::diag::{FileError, PackageError, Severity, SourceDiagnostic, Tracepoint};
use typst::foundations::{Binding, Bytes, Dict, Value, sys};
use typst::introspection::DocumentPosition;
use typst::layout::Abs;
use typst::syntax::package::{PackageInfo, PackageManifest, PackageSpec, TemplateInfo};
use typst::syntax::{DiagSpan, Span, SubRange};
use typst::{Library, LibraryExt as _, World as _};
use typst_kit::diagnostics::DiagnosticFormat;
use typst_kit::files::FileStore;
use typst_layout::PagedDocument;

use crate::errors::Failure;
use crate::fixture::{file_id, local_package, local_packages, project, tempdir};

// --- [FIXTURES] ------------------------------------------------------------------------

#[derive(Debug, Eq, PartialEq, Serialize, Deserialize)]
struct BatchInput {
    title: String,
    revision: i64,
}

fn manifest(spec: &PackageSpec, entrypoint: &str, template: Option<TemplateInfo>) -> Result<String, Failure> {
    let mut manifest = PackageManifest::new(PackageInfo::new(spec.name.clone(), spec.version, entrypoint));
    manifest.template = template;
    Ok(toml::to_string(&manifest)?)
}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [INPUTS]

#[test]
fn compile_records_inject_distinct_inputs_without_modifying_base_project() -> Result<(), Failure> {
    let source = "#metadata(sys.inputs) <inputs>\n= #sys.inputs.title\n";
    let mut project = project(source)?;
    let initial = BatchInput { title: "alpha".to_owned(), revision: 1 };
    project.set_inputs(inputs(&initial)?);
    let sel = selector(&project, "<inputs>")?;
    let queried_inputs = |document: &PagedDocument| query::<BatchInput>(document, &sel).map(|item| item.map(|item| item.value)).collect::<Result<Vec<_>, _>>();

    let records = [BatchInput { title: "one".to_owned(), revision: 10 }, BatchInput { title: "two".to_owned(), revision: 20 }];
    let values = records
        .par_iter()
        .map_init(
            || {
                project.records::<PagedDocument, _>(|snapshot, &record: &&BatchInput| {
                    snapshot.set_inputs(inputs(record)?);
                    Ok(())
                })
            },
            |compile, record| compile(record),
        )
        .map(|(record, result)| Ok((record, queried_inputs(&result?.output)?)))
        .collect::<Result<Vec<_>, TypstError>>()?;
    assert!(core::iter::zip(&values, &records).all(|((record, values), expected)| *record == expected && values.as_slice() == core::slice::from_ref(expected)));
    assert_eq!(queried_inputs(&compile::<PagedDocument>(&project)?.output)?, [initial]);
    Ok(())
}

#[test]
fn native_inputs_supply_binary_assets_and_lengths_without_text_conversion() -> Result<(), Failure> {
    let project = project("#image(sys.inputs.icon, width: sys.inputs.extent, alt: \"Sample\")\n#metadata(sys.inputs.extent) <width>")?;
    let extents = [Abs::pt(48.0), Abs::mm(14.0)];
    let configure = project.records::<PagedDocument, Abs>(|snapshot, &extent| {
        snapshot.set_inputs(Dict::from_iter([("icon".into(), Value::Bytes(Bytes::new(PNG_1X1))), ("extent".into(), Value::Length(extent.into()))]));
        Ok(())
    });
    let widths = extents
        .into_iter()
        .map(configure)
        .map(|(extent, result)| {
            let document = result?;
            let element = document.select("<width>")?.next().ok_or(core::panic::Location::caller())?;
            assert_matches!(element.value.to_packed::<typst::introspection::MetadataElem>().map(|item| &item.value), Some(Value::Length(length)) if *length == extent.into());
            Ok(extent)
        })
        .collect::<Result<Vec<_>, Failure>>()?;
    assert_eq!(widths, extents);
    Ok(())
}

#[test]
fn retained_document_uses_the_source_and_page_from_its_own_revision() -> Result<(), Failure> {
    let mut project = project("#include \"part.typ\"")?;
    let part = file_id("part.typ")?;
    let original = "\u{feff}Overview\n#pagebreak()\n#metadata(42) <key>";
    project.revise_files(|files| files.overlay.extend([(part, Bytes::from_string(original))]));
    let first = project.compile::<PagedDocument>()?;
    project.revise_files(|files| files.overlay.extend([(part, Bytes::from_string("#metadata(7) <key>"))]));
    let second = project.compile::<PagedDocument>()?;
    let prior = first.query::<i64>("<key>").ok()?;
    let current = second.query::<i64>("<key>").ok()?;
    assert_matches!(&prior, deref!([item]) if item.value == 42 && item.span.id() == Some(part)
        && matches!(&item.position, Some(DocumentPosition::Paged(position)) if position.page.get() == 2));
    assert_matches!(&current, deref!([item]) if item.value == 7 && matches!(&item.position, Some(DocumentPosition::Paged(position)) if position.page.get() == 1));
    assert_eq!(first.world.file(part)?.as_slice(), original.as_bytes());
    assert_eq!(first.world.source(part)?.text(), original.trim_start_matches('\u{feff}'));
    Ok(())
}

#[test]
fn replacing_inputs_preserves_caller_bindings_in_sys_and_std() -> Result<(), Failure> {
    let mut system = sys::module(Dict::new());
    system.scope_mut().define("locale", "fa");
    let mut library = Library::builder().build();
    library.global.scope_mut().bind("sys".into(), Binding::detached(system));
    let mut standard = library.global.clone();
    let mut local = sys::module(Dict::new());
    local.scope_mut().define("locale", "en");
    standard.scope_mut().bind("sys".into(), Binding::detached(local));
    standard.scope_mut().define("marker", "retained");
    library.std = Binding::detached(standard);
    let main = file_id("main.typ")?;
    let source = "#metadata((sys.locale, std.sys.locale, sys.inputs.title, std.sys.inputs.title, std.marker)) <values>";
    let files = Files { overlay: HashMap::from([(main, Bytes::from_string(source))]), ..Files::default() };
    let mut project = Project::from_library(library, fonts::embedded(), FileStore::new(files), main, "2026-01-01T00:00Z[UTC]".parse()?);
    project.set_inputs(inputs(&HashMap::from([("title", "Atlas")]))?);
    let output = compile::<PagedDocument>(&project)?.output;
    let results = query::<[String; 5]>(&output, &selector(&project, "<values>")?).collect::<Result<Vec<_>, _>>()?;
    assert_matches!(&results, deref!([item]) if item.value == ["fa", "en", "Atlas", "Atlas", "retained"]);
    Ok(())
}

#[test]
fn native_bindings_are_scoped_to_revisions_and_available_through_std() -> Result<(), Failure> {
    let mut project = project("#metadata((length-unit, std.length-unit, sys.inputs.precision)) <units>")?;
    project.revise_scope(|scope| {
        scope.define("length-unit", "mm");
    });
    project.set_inputs(inputs(&HashMap::from([("precision", 3)]))?);
    let first = project.compile::<PagedDocument>()?;
    project.revise_scope(|scope| {
        scope.bind("length-unit".into(), Binding::detached("cm"));
    });
    let second = project.compile::<PagedDocument>()?;
    let units = |document: &rasm_typst::Document<PagedDocument>| document.query::<(String, String, u8)>("<units>").ok();
    assert_matches!(&units(&first)?, deref!([item]) if item.value == ("mm".into(), "mm".into(), 3));
    assert_matches!(&units(&second)?, deref!([item]) if item.value == ("cm".into(), "cm".into(), 3));
    Ok(())
}

#[test]
fn invalid_input_encoding_is_refused_without_replacing_previous_inputs() -> Result<(), Failure> {
    let mut project = project("#metadata(sys.inputs) <inputs>")?;
    project.set_inputs(inputs(&HashMap::from([("revision", 42)]))?);
    let [(_, result)] = [23].map(project.records::<PagedDocument, _>(|snapshot, record| {
        snapshot.set_inputs(inputs(record)?);
        Ok(())
    }));
    assert_matches!(result, Err(TypstError::Input { .. }));
    let compiled = compile::<PagedDocument>(&project)?;
    let queried = query::<HashMap<String, i64>>(&compiled.output, &selector(&project, "<inputs>")?).collect::<Result<Vec<_>, _>>()?;
    assert_matches!(&queried, deref!([item]) if item.value == HashMap::from([("revision".into(), 42)]));
    Ok(())
}

// --- [STREAMS]

#[tokio::test]
async fn asynchronous_preview_keeps_the_edited_revision_and_prepares_inputs_off_thread() -> Result<(), Failure> {
    let mut editor = project("#metadata(sys.inputs.title) <result>")?.map_storage(Arc::new).into_editor();
    editor.edit(editor.main, |source| source.edit(10..10, "\"First \" + "))?;
    let runtime = std::thread::current().id();
    let preview = Arc::new(editor.clone()).compile_async::<PagedDocument>(move |snapshot| {
        assert_ne!(std::thread::current().id(), runtime);
        snapshot.set_inputs(inputs(&BatchInput { title: "Async".into(), revision: 3 })?);
        Ok(())
    });
    editor.edit(editor.main, |source| source.edit(11..16, "Next"))?;
    let document = preview.await?;
    let result = document.query::<String>("<result>").ok()?;
    assert_matches!(&result, deref!([item]) if item.value == "First Async");
    assert!(editor.source(editor.main)?.text().contains("Next"));
    Ok(())
}

#[tokio::test]
async fn native_stream_keeps_local_records_and_partial_projection_errors_after_the_host_is_dropped() -> Result<(), Failure> {
    let records = [Rc::new(1), Rc::new(0), Rc::new(2)];
    let results = {
        let base = Arc::new(project("#metadata(sys.inputs.value) <field>")?);
        base.stream::<PagedDocument, _, _>(stream::iter(&records), Delivery::Ready(NonZero::<usize>::MIN), |snapshot, &record| {
            snapshot.set_inputs(match **record {
                0 => inputs(&0)?,
                value => Dict::from_iter([("value".into(), Value::Int(value))]),
            });
            Ok(())
        })
    };
    let values = results
        .map(|(record, output)| {
            let data = output.and_then(|document| document.evaluate("query(<field>).first().value"));
            (record, data.map(|result| result.value))
        })
        .collect::<Vec<_>>()
        .await;
    assert_matches!(&values, deref!([(one, Ok(Value::Int(1))), (zero, Err(TypstError::Input { .. })), (two, Ok(Value::Int(2)))])
        if Rc::ptr_eq(one, &records[0]) && Rc::ptr_eq(zero, &records[1]) && Rc::ptr_eq(two, &records[2]));
    Ok(())
}

#[tokio::test]
async fn stream_preserves_record_identity_through_failure_without_an_unpin_bound() -> Result<(), Failure> {
    let mut project = project("")?;
    let [first, missing, last] = ["first.typ", "missing.typ", "last.typ"].try_map(file_id)?;
    project.revise_files(|files| files.overlay.extend([(first, Bytes::from_string("One")), (last, Bytes::from_string("Three"))]));
    let project = Arc::new(project);
    let records = stream::iter([first, missing, last]).then(async |entry| entry);
    let mut stream = pin!(project.stream::<PagedDocument, _, _>(records, Delivery::Ordered(const { NonZero::new(2).unwrap() }), |snapshot, &entry| {
        snapshot.main = entry;
        Ok(())
    }));
    let (record, output) = stream.next().await.ok_or(core::panic::Location::caller())?;
    assert_eq!(record, first);
    assert!(output?.world.files.ids().any(|id| id == first));
    assert_matches!(stream.next().await, Some((entry, Err(TypstError::Diagnostics { .. }))) if entry == missing);
    let (entry, final_result) = stream.next().await.ok_or(core::panic::Location::caller())?;
    assert_eq!(entry, last);
    let files = final_result?.world.files.ids().collect::<HashSet<_>>();
    assert!(files.contains(&last) && !files.contains(&first));
    assert!(stream.next().await.is_none());
    Ok(())
}

// --- [DIAGNOSTICS]

#[test]
fn compile_reports_source_error_at_exact_one_based_location() -> Result<(), Failure> {
    let project = project("= Heading\n#let x = unknown_ident\n")?;
    let outcome = compile::<PagedDocument>(&project);
    assert_matches!(
        &outcome,
        Err(TypstError::Diagnostics {
            diagnostics: deref!([Diagnostic { severity: Severity::Error, location: Some(location), .. }]),
            report,
            world: None,
        }) if location.to_string() == "main.typ:2:10" && report.contains("unknown_ident") && location.id == project.main
            && (location.end.line, location.end.utf32) == (1, 22) && project.source(location.id)?.text().get(location.range.clone()) == Some("unknown_ident")
    );
    Ok(())
}

#[test]
fn stale_subrange_retains_independent_hint_and_trace_locations() -> Result<(), Failure> {
    let project = project("\u{feff}short")?;
    let root = project.source(project.main)?.root().span();
    let range = SubRange::new(0, 6).ok_or(core::panic::Location::caller())?;
    let diagnostics = [SourceDiagnostic::warning(DiagSpan::from_span(root, Some(range)), "Stale selection")
        .with_spanned_hint("Raw text", DiagSpan::from_range(project.main, 3..8))
        .with_tracepoint(Tracepoint::Show("item".into()), root)
        .with_tracepoint(Tracepoint::Call(None), Span::detached())];
    assert_matches!(locations(&project, &diagnostics).next(), Some(Diagnostic {
        location: None,
        hints: deref!([(_, Some(Location { coordinates: Coordinates::File, start, .. }))]),
        trace: deref!([(Tracepoint::Show(_), Some(Location { coordinates: Coordinates::Source, end, .. })), (Tracepoint::Call(None), None)]),
        ..
    }) if start.offset_utf16 == 1 && end.offset_utf16 == 5);
    let text = report(&project, &diagnostics, DiagnosticFormat::Human);
    assert!(text.contains("Stale selection") && text.contains("Raw text") && text.contains("main.typ:1:1"));
    Ok(())
}

#[test]
fn diagnostic_json_retains_locations_and_detached_hints() -> Result<(), Failure> {
    let project = project("= Heading\nSecond line")?;
    let source = project.source(project.main())?;
    let warning = SourceDiagnostic::warning(source.root().span(), "Document warning").with_hint("Revise heading");
    let error = SourceDiagnostic::error(DiagSpan::detached(), "Missing data");
    let revision = Revision::new(|id, _| (id.get().vpath().get_without_slash(), 7), locations(&project, [&warning, &error]));
    let next = Revision::new(|id, _| (id.get().vpath().get_without_slash(), 8), locations(&project, [&error]));
    assert_matches!(revision.changes(&next).collect::<Vec<_>>().as_slice(), &[(Some(&"main.typ"), [])]);
    insta::assert_json_snapshot!(revision.files.values().flatten().collect::<Vec<_>>(), @r###"
    [
      {
        "severity": "warning",
        "range": {
          "start": 0,
          "end": 21
        },
        "coordinates": "source",
        "file": [
          "main.typ",
          7
        ],
        "start": {
          "line": 0,
          "utf8": 0,
          "utf16": 0,
          "utf32": 0,
          "offset_utf16": 0
        },
        "end": {
          "line": 1,
          "utf8": 11,
          "utf16": 11,
          "utf32": 11,
          "offset_utf16": 21
        },
        "message": "Document warning",
        "hints": [
          [
            "Revise heading",
            null
          ]
        ],
        "trace": []
      },
      {
        "severity": "error",
        "message": "Missing data",
        "hints": [],
        "trace": []
      }
    ]
    "###);
    Ok(())
}

// --- [PACKAGES]

#[test]
fn native_calls_follow_package_assets_and_page_context_without_parsing_arguments() -> Result<(), Failure> {
    let folder = tempdir()?;
    let spec: PackageSpec = "@local/widget:1.2.3".parse()?;
    let entrypoint = "lib.typ";
    let manifest = manifest(&spec, entrypoint, None)?;
    let function = br#"#let entry(value) = context [#metadata((value, read("units.txt"), counter(page).get().first())) <answer>]"#;
    let packages = local_package(folder.path(), &spec, &[("typst.toml", manifest.as_bytes()), (entrypoint, function), ("units.txt", b"mm")])?;
    let mut project = project("Main text")?;
    project.revise_files(|files| {
        files.packages = Some(packages);
        files.locked = Some(HashSet::from([spec.clone()]));
    });
    assert_eq!(package_closure(project.dependencies().1), HashSet::new());
    let literal = r#"#panic("never read as markup")"#;
    let compiled = project.compose::<PagedDocument>(call(spec.to_string(), "entry", [literal]))?;
    let queried = compiled.query::<(String, String, u8)>("<answer>").ok()?;
    assert_matches!(&queried, deref!([item]) if item.value == (literal.into(), "mm".into(), 1));
    assert_eq!(package_closure(compiled.world.files.ids()), HashSet::from([spec]));
    assert_eq!(project.source(project.main)?.text(), "Main text");
    Ok(())
}

#[test]
fn template_instantiation_preserves_relative_paths_and_bytes() -> Result<(), Failure> {
    let folder = tempdir()?;
    let spec: PackageSpec = "@local/widget:1.2.3".parse()?;
    let entrypoint = "lib.typ";
    let template_path = "starter";
    let template_main = "nested/main.typ";
    let template_data = "data.bin";
    let source = format!("#import \"{spec}\": wrap\n#metadata(wrap(read(\"../data.bin\", encoding: none))) <data>");
    let manifest = manifest(&spec, entrypoint, Some(TemplateInfo::new(template_path, template_main)))?;
    let packages = local_package(folder.path(), &spec, &[
        ("typst.toml", manifest.as_bytes()),
        (&format!("{template_path}/{template_main}"), source.as_bytes()),
        (&format!("{template_path}/{template_data}"), &[1_u8, 12, 255]),
        (entrypoint, b"#let wrap(data) = data"),
    ])?;
    let project = Project::from_package(Files { packages: Some(packages), ..Files::default() }, &spec, "2026-05-01T00:00Z[UTC]".parse()?)?;
    assert_eq!(project.main, file_id(template_main)?);
    assert_eq!(project.files.loader.overlay, HashMap::from([(project.main, Bytes::from_string(source)), (file_id(template_data)?, Bytes::new([1_u8, 12, 255]))]));
    let output = project.compile::<PagedDocument>()?;
    let values = output.query::<Vec<u8>>("<data>").ok()?;
    assert_matches!(&values, deref!([item]) if item.value == [1_u8, 12, 255]);
    assert_eq!(package_closure(output.world.files.ids()), HashSet::from([spec]));
    Ok(())
}

#[test]
fn template_refuses_unavailable_package_with_spec() -> Result<(), Failure> {
    let spec = "@local/does-not-exist:0.0.1".parse()?;
    let resolved = Project::from_package(Files { packages: Some(local_packages(None)), ..Files::default() }, &spec, "2026-05-01T00:00Z[UTC]".parse()?);
    assert_matches!(resolved, Err(TypstError::Template { spec: refused, source: FileError::Package(PackageError::NotFound(missing)) }) if refused == spec && missing == spec);
    Ok(())
}
