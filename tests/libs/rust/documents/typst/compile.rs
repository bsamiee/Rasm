use core::assert_matches;
use std::collections::{HashMap, HashSet};
use std::path::Path;

use rasm_typst::TypstError;
use rasm_typst::compilation::{compile, query, query_iter, selector};
use rasm_typst::diagnostics::{Diagnostic, Location, locations};
use rasm_typst::files::{package_closure, template};
use serde::{Deserialize, Serialize};
use typst::World as _;
use typst::diag::{FileError, PackageError, Severity, SourceDiagnostic};
use typst::foundations::Bytes;
use typst::syntax::DiagSpan;
use typst::syntax::package::{PackageInfo, PackageManifest, PackageSpec, TemplateInfo};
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
    project.set_inputs(&initial)?;
    let sel = selector(&project, "<inputs>")?;
    let queried_inputs = |document: &PagedDocument| query_iter::<_, BatchInput>(document, &sel).map(|item| item.map(|(_, value)| value)).collect::<Result<Vec<_>, _>>();

    let records = [BatchInput { title: "one".to_owned(), revision: 10 }, BatchInput { title: "two".to_owned(), revision: 20 }];
    let values = project.compile_records::<PagedDocument, _>(&records).into_iter().map(|result| queried_inputs(&result?.output)).collect::<Result<Vec<_>, _>>()?;
    assert_eq!(values, records.map(|record| [record]));
    assert_eq!(queried_inputs(&compile::<PagedDocument>(&project)?.output)?, [initial]);
    Ok(())
}

#[test]
fn invalid_input_encoding_is_refused_without_replacing_previous_inputs() -> Result<(), Failure> {
    let mut project = project("#metadata(sys.inputs) <inputs>")?;
    project.set_inputs(&HashMap::from([("revision", 42)]))?;
    assert_matches!(project.set_inputs(&23), Err(TypstError::Deserialize { element: None, .. }));
    let compiled = compile::<PagedDocument>(&project)?;
    let queried = query::<PagedDocument, HashMap<String, i64>>(&compiled.output, &selector(&project, "<inputs>")?).ok()?;
    assert_eq!(queried.into_iter().map(|(_, value)| value).collect::<Vec<_>>(), [HashMap::from([("revision".into(), 42)])]);
    Ok(())
}

// --- [DIAGNOSTICS]

#[test]
fn compile_reports_source_error_at_exact_one_based_location() -> Result<(), Failure> {
    let project = project("= Heading\n#let x = unknown_ident\n")?;
    let outcome = compile::<PagedDocument>(&project);
    assert_matches!(
        &outcome,
        Err(TypstError::Typst {
            diagnostics: deref!([Diagnostic { severity: Severity::Error, location: Some(Location { file, line: 2, column: 10, end_line: 2, end_column: 23 }), .. }]),
            report,
        }) if file == Path::new("main.typ") && report.contains("unknown_ident")
    );
    Ok(())
}

#[test]
fn diagnostic_json_retains_locations_and_detached_hints() -> Result<(), Failure> {
    let project = project("= Heading\nSecond line")?;
    let source = project.source(project.main())?;
    let mut warning = SourceDiagnostic::warning(source.root().span(), "Document warning");
    warning.hint("Revise heading");
    insta::assert_json_snapshot!(locations(&project, &[warning, SourceDiagnostic::error(DiagSpan::detached(), "Missing data")]), @r###"
    [
      {
        "severity": "warning",
        "file": "main.typ",
        "line": 1,
        "column": 1,
        "end_line": 2,
        "end_column": 12,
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
fn imported_local_package_is_reported_in_package_closure() -> Result<(), Failure> {
    let folder = tempdir()?;
    let spec: PackageSpec = "@local/widget:1.2.3".parse()?;
    let entrypoint = "lib.typ";
    let manifest = manifest(&spec, entrypoint, None)?;
    let packages = local_package(folder.path(), &spec, &[("typst.toml", manifest.as_bytes()), (entrypoint, b"#let answer = 29")])?;
    let mut project = project(format!("#import \"{spec}\": answer\n#metadata(answer) <answer>"))?;
    project.revise_files(|files| {
        files.packages = Some(packages);
        files.locked = Some(HashSet::from([spec.clone()]));
    });
    assert_eq!(package_closure(&mut project.files), HashSet::new());
    let compiled = compile::<PagedDocument>(&project)?;
    let queried = query::<PagedDocument, i64>(&compiled.output, &selector(&project, "<answer>")?).ok()?;
    assert_eq!(queried.into_iter().map(|(_, value)| value).collect::<Vec<_>>(), [29]);
    assert_eq!(package_closure(&mut project.files), HashSet::from([spec]));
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
    let manifest = manifest(&spec, entrypoint, Some(TemplateInfo::new(template_path, template_main)))?;
    let packages = local_package(folder.path(), &spec, &[
        ("typst.toml", manifest.as_bytes()),
        (&format!("{template_path}/{template_main}"), b"Main"),
        (&format!("{template_path}/{template_data}"), &[1_u8, 12, 255]),
        (entrypoint, b"#let outside = true"),
    ])?;
    let (files, main) = template(&packages, &spec)?;
    assert_eq!(main, file_id(template_main)?);
    assert_eq!(files, HashMap::from([(main, Bytes::new(b"Main")), (file_id(template_data)?, Bytes::new([1_u8, 12, 255]))]));
    Ok(())
}

#[test]
fn template_refuses_unavailable_package_with_spec() -> Result<(), Failure> {
    let spec = "@local/does-not-exist:0.0.1".parse()?;
    let resolved = template(&local_packages(None), &spec);
    assert_matches!(resolved, Err(TypstError::Template { spec: refused, source: FileError::Package(PackageError::NotFound(missing)) }) if refused == spec && missing == spec);
    Ok(())
}
