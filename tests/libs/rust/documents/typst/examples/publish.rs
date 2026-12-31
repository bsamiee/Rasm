use std::env;
use std::error::Error;
use std::path::PathBuf;

use cap_std::ambient_authority;
use cap_std::fs::Dir;
use codespan_reporting::term::Config;
use codespan_reporting::term::termcolor::{ColorChoice, StandardStream};
use jiff::ZonedDateTime;
use merman::svg::export::NativeFontLimits;
use merman::{OperationControl, Renderer};
use rasm_typst::compilation::inputs;
use rasm_typst::export::publication::Publication;
use rasm_typst::export::{Plan, timestamp};
use rasm_typst::{Project, diagnostics, diagrams};
use serde::Serialize;
use typst::syntax::VirtualPath;
use typst_bundle::{Bundle, BundleOptions};
use typst_pdf::{PdfOptions, PdfStandard, PdfStandards};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Serialize)]
struct Edition {
    series: String,
    number: usize,
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() -> Result<(), Box<dyn Error>> {
    let mut arguments = env::args().skip(1);
    let root = PathBuf::from(arguments.next().ok_or("expected a project directory and entry file")?);
    let entry = VirtualPath::new(arguments.next().ok_or("expected a project directory and entry file")?)?;
    let now = "2026-12-18T10:00:00Z[UTC]".parse::<ZonedDateTime>()?;
    let mut project = Project::open(&root, entry, now)?;
    project.revise_files(|files| {
        files.layout("layout")?;
        files.figures("figures")?;
        files.diagrams("diagrams")
    })?;
    project.set_inputs(inputs(&Edition { series: "Materials".into(), number: 1 })?);

    let renderer = Renderer::new();
    let control = OperationControl::new();
    let request = diagrams::svg_request(&project.fonts, ["Libertinus Serif", "DejaVu Sans Mono"], renderer.default_svg_request(), NativeFontLimits::default(), &control)?;
    let compiled = diagrams::Compiler::new(renderer, request).compile::<Bundle>(&project, &control);
    let document = compiled.output?;
    diagnostics::emit(&mut StandardStream::stderr(ColorChoice::Auto).lock(), &Config::default(), &document.world, &document.warnings)?;
    compiled.errors.into_iter().next().map_or(Ok(()), Err)?;

    let standards = PdfStandards::new(&[PdfStandard::A_3u]).map_err(|error| error.message().to_string())?;
    let pdf = PdfOptions { timestamp: timestamp(&project.now), standards, ..PdfOptions::default() };
    let files = document.bundle(&BundleOptions { pdf, ..BundleOptions::default() }, None).ok().map_err(|errors| format!("{errors:?}"))?;
    let output = Dir::open_ambient_dir(root, ambient_authority())?;
    let report = Publication::new(output).publish(&Plan::from(&files));
    report.errors.into_iter().next().map_or(Ok(()), |error| Err(error.into()))
}
