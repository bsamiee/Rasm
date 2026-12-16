use core::assert_matches;
use std::collections::{HashMap, HashSet};

use rasm_typst::{Files, HttpDownloader, Project, TypesetError, compile, compile_records, diagnostics, package_closure, query, selector, set_inputs, template};
use serde::{Deserialize, Serialize};
use typst::diag::{FileError, PackageError, SourceDiagnostic};
use typst::syntax::package::{PackageSpec, PackageVersion};
use typst::syntax::{DiagSpan, VirtualPath};
use typst::{Features, World as _};
use typst_kit::packages::{FsPackages, SystemPackages, UniversePackages};
use typst_layout::PagedDocument;

use crate::fixture::{Failure, file_id, fixed_now, fonts_store, memory_project};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Eq, PartialEq, Serialize, Deserialize)]
struct BatchInput {
    title: String,
    revision: i64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn compile_reports_source_error_at_exact_one_based_location() -> Result<(), Failure> {
    let project = memory_project("main.typ", &[("main.typ", "= Heading\n#let x = unknown_ident\n")], Features::default())?;
    let outcome = compile::<PagedDocument>(&project);
    assert_matches!(
        outcome,
        Err(TypesetError::Typst { diagnostics, report: rendered })
            if diagnostics.len() == 1
                && diagnostics[0].severity == typst::diag::Severity::Error
                && diagnostics[0].location.as_ref().is_some_and(|loc| loc.file == std::path::Path::new("main.typ") && (loc.line, loc.column, loc.end_line, loc.end_column) == (2, 10, 2, 23))
                && rendered.contains("unknown_ident")
    );
    Ok(())
}

#[test]
fn diagnostic_json_retains_locations_and_detached_hints() -> Result<(), Failure> {
    let project = memory_project("main.typ", &[("main.typ", "= Heading\nSecond line")], Features::default())?;
    let source = project.source(file_id("main.typ")?)?;
    let mut warning = SourceDiagnostic::warning(source.root().span(), "Document warning");
    warning.hint("Revise heading");
    let messages = [warning, SourceDiagnostic::error(DiagSpan::detached(), "Missing data")];
    insta::assert_json_snapshot!(diagnostics(&project, &messages), @r###"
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

#[test]
fn compile_records_inject_distinct_inputs_without_modifying_base_project() -> Result<(), Failure> {
    let source = "#metadata(sys.inputs) <inputs>\n= #sys.inputs.title\n";
    let mut project = memory_project("main.typ", &[("main.typ", source)], Features::default())?;
    let initial = BatchInput { title: "alpha".to_owned(), revision: 1 };
    set_inputs(&mut project, &initial)?;
    let sel = selector(&project, "<inputs>")?;

    let records = vec![BatchInput { title: "one".to_owned(), revision: 10 }, BatchInput { title: "two".to_owned(), revision: 20 }];
    let results = compile_records::<PagedDocument, _, _, _>(&project, records.clone());
    let values = results
        .into_iter()
        .map(|result| {
            let warned = result?;
            let items = query::<PagedDocument, BatchInput>(&warned.output, &sel).ok().map_err(Failure::Errors)?;
            Ok::<_, Failure>(items.into_iter().map(|(_, value)| value).collect::<Vec<_>>())
        })
        .collect::<Result<Vec<_>, _>>()?;
    assert_eq!(values, records.into_iter().map(|record| vec![record]).collect::<Vec<_>>());
    let compiled = compile::<PagedDocument>(&project)?;
    let queried = query::<PagedDocument, BatchInput>(&compiled.output, &sel).ok().map_err(Failure::Errors)?;
    assert_eq!(queried.into_iter().map(|(_, value)| value).collect::<Vec<_>>(), vec![initial]);
    Ok(())
}

#[test]
fn invalid_input_encoding_is_refused_without_replacing_previous_inputs() -> Result<(), Failure> {
    let mut project = memory_project("main.typ", &[("main.typ", "#metadata(sys.inputs) <inputs>")], Features::default())?;
    set_inputs(&mut project, &HashMap::from([("revision", 42)]))?;
    assert_matches!(set_inputs(&mut project, &23), Err(TypesetError::Deserialize { element: None, .. }));
    let compiled = compile::<PagedDocument>(&project)?;
    let queried = query::<PagedDocument, HashMap<String, i64>>(&compiled.output, &selector(&project, "<inputs>")?).ok().map_err(Failure::Errors)?;
    assert_eq!(queried.into_iter().map(|(_, value)| value).collect::<Vec<_>>(), vec![HashMap::from([("revision".into(), 42)])]);
    Ok(())
}

#[test]
fn imported_local_package_is_reported_in_package_closure() -> Result<(), Failure> {
    let folder = crate::fixture::tempdir()?;
    let path = folder.path().join("local/widget/1.2.3");
    fs_err::create_dir_all(&path)?;
    fs_err::write(path.join("typst.toml"), "[package]\nname = \"widget\"\nversion = \"1.2.3\"\nentrypoint = \"lib.typ\"\n")?;
    fs_err::write(path.join("lib.typ"), "#let answer = 29")?;
    let spec = PackageSpec { namespace: "local".into(), name: "widget".into(), version: PackageVersion { major: 1, minor: 2, patch: 3 } };
    let packages = SystemPackages::from_parts(Some(FsPackages::new(folder.path())), None, UniversePackages::with_url(HttpDownloader(reqwest::blocking::Client::new()), "http://127.0.0.1:1"));
    let mut project = Project::new(
        &HashMap::<String, String>::new(),
        Features::default(),
        fonts_store(),
        Files {
            overlay: HashMap::from([(file_id("main.typ")?, typst::foundations::Bytes::from_string("#import \"@local/widget:1.2.3\": answer\n#metadata(answer) <answer>"))]),
            packages: Some(packages),
            locked: Some(HashSet::from([spec.clone()])),
            ..Files::default()
        },
        VirtualPath::new("main.typ")?,
        fixed_now()?,
    )?;
    assert_eq!(package_closure(&mut project.files), HashSet::new());
    let compiled = compile::<PagedDocument>(&project)?;
    let queried = query::<PagedDocument, i64>(&compiled.output, &selector(&project, "<answer>")?).ok().map_err(Failure::Errors)?;
    assert_eq!(queried.into_iter().map(|(_, value)| value).collect::<Vec<_>>(), vec![29]);
    assert_eq!(package_closure(&mut project.files), HashSet::from([spec]));
    Ok(())
}

#[test]
fn template_instantiation_preserves_relative_paths_and_bytes() -> Result<(), Failure> {
    let folder = crate::fixture::tempdir()?;
    let path = folder.path().join("local/widget/1.2.3");
    fs_err::create_dir_all(path.join("starter/nested"))?;
    fs_err::write(path.join("typst.toml"), "[package]\nname = \"widget\"\nversion = \"1.2.3\"\nentrypoint = \"lib.typ\"\n[template]\npath = \"starter\"\nentrypoint = \"nested/main.typ\"\n")?;
    fs_err::write(path.join("starter/nested/main.typ"), "Main")?;
    fs_err::write(path.join("starter/data.bin"), [1_u8, 12, 255])?;
    fs_err::write(path.join("lib.typ"), "#let outside = true")?;
    let spec = PackageSpec { namespace: "local".into(), name: "widget".into(), version: PackageVersion { major: 1, minor: 2, patch: 3 } };
    let packages = SystemPackages::from_parts(Some(FsPackages::new(folder.path())), None, UniversePackages::with_url(HttpDownloader(reqwest::blocking::Client::new()), "http://127.0.0.1:1"));
    let (files, main) = template(&packages, &spec)?;
    assert_eq!(main, file_id("nested/main.typ")?);
    assert_eq!(
        files.into_iter().map(|(id, bytes)| (id, bytes.as_slice().to_vec())).collect::<HashMap<_, _>>(),
        HashMap::from([(file_id("nested/main.typ")?, b"Main".to_vec()), (file_id("data.bin")?, vec![1, 12, 255])])
    );
    Ok(())
}

#[test]
fn template_refuses_unavailable_package_with_spec() {
    let spec = PackageSpec { namespace: "local".into(), name: "does-not-exist".into(), version: PackageVersion { major: 0, minor: 0, patch: 1 } };
    let packages = SystemPackages::from_parts(None, None, UniversePackages::with_url(HttpDownloader(reqwest::blocking::Client::new()), "http://127.0.0.1:1"));
    assert_matches!(template(&packages, &spec), Err(TypesetError::Template { spec: refused, source: FileError::Package(PackageError::NotFound(missing)) }) if refused == spec && missing == spec);
}
