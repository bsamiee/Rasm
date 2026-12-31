#![feature(default_field_values, iter_next_chunk)]

use core::error::Error;
use core::num::NonZero;
use std::collections::HashMap;
use std::env;
use std::path::{Path, PathBuf};

use cap_std::ambient_authority;
use cap_std::fs::Dir;
use jiff::ZonedDateTime;
use nonempty_collections::{IntoNonEmptyIterator as _, NonEmptyIterator as _};
use rasm_typst::Project;
use rasm_typst::export::imposition::{Layout, Stock};
use rasm_typst::export::publication::Publication;
use rasm_typst::export::{Output, Plan, timestamp};
use serde::{Deserialize, Serialize};
use typst::foundations::{Bytes, NativeElement as _, dict};
use typst::introspection::{DocumentPosition, MetadataElem, PagedPosition};
use typst::layout::{Axes, Size};
use typst::syntax::VirtualPath;
use typst_html::{HtmlDocument, HtmlOptions};
use typst_layout::PagedDocument;
use typst_pdf::PdfOptions;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Deserialize, Serialize)]
struct Opening {
    record: String,
    mark: String,
    units: u64,
    #[serde(skip_serializing)]
    revision: u64,
}

#[derive(Serialize)]
struct Position {
    page: NonZero<usize>,
    x: f64,
    y: f64,
}

impl From<PagedPosition> for Position {
    fn from(position: PagedPosition) -> Self { Self { page: position.page, x: position.point.x.to_pt(), y: position.point.y.to_pt() } }
}

#[derive(Serialize)]
struct Location {
    #[serde(flatten)]
    opening: Opening,
    html: String,
    #[serde(flatten)]
    position: Position,
    occurrences: Vec<Position>,
}

#[derive(Serialize)]
struct Edition<'file> {
    revision: u64,
    register: &'file str,
    reading: &'file str,
    press: &'file str,
    marks: usize,
    units: u64,
    locations: Vec<Location>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn publish(project: &mut Project, directory: &Path, requested: impl Fn(&Opening) -> bool) -> Result<String, Box<dyn Error>> {
    let register = "register.json";
    let output = Dir::open_ambient_dir(directory, ambient_authority())?;
    project.set_inputs(dict!("register" => Bytes::new(output.read(register)?)));
    let paged = project.compile::<PagedDocument>()?;
    let web = project.compile::<HtmlDocument>()?;
    let metadata = MetadataElem::ELEM.select();
    let schedule = paged
        .query_iter::<Opening>(&metadata)
        .map(|entry| {
            let row = entry?;
            let position = row.position.and_then(DocumentPosition::as_paged).ok_or_else(|| format!("{} has no page", row.value.mark))?;
            Ok((row.value, position))
        })
        .collect::<Result<Vec<_>, Box<dyn Error>>>()?;
    let anchors = web
        .query_iter::<Opening>(&metadata)
        .map(|entry| {
            let row = entry?;
            let anchor = row.anchor.ok_or_else(|| format!("{} has no link target", row.value.mark))?;
            Ok((row.value.record, anchor))
        })
        .collect::<Result<HashMap<_, _>, Box<dyn Error>>>()?;

    let (opening, reprint) = schedule.iter().find(|(row, _)| requested(row)).ok_or_else(|| format!("no reprint target in {}", directory.display()))?;
    let revision = opening.revision;
    let record = opening.record.clone();
    let pages = paged.output.pages();
    let sequence = (1..=pages.len()).map(NonZero::new).chain([Some(reprint.page)]).collect::<Vec<_>>();
    let trim = pages[reprint.page.get() - 1].frame.size();
    let stock = Stock { size: Size::new(trim.x + trim.x, trim.y), trim, .. };
    let layout = Layout::Grid {
        dimensions: Axes::new(const { NonZero::new(2).unwrap() }, NonZero::<usize>::MIN),
        reading: typst::layout::Dir::LTR,
        gutter: Size::default(),
        duplex: None,
        cut_and_stack: false,
    };
    let job = layout.impose(&paged.output, &sequence, |_| stock)?;

    let reading = project.main.vpath().with_extension("pdf");
    let html = project.main.vpath().with_extension("html");
    let press = VirtualPath::new("press.pdf")?;
    let edition = Edition {
        revision,
        register,
        reading: reading.get_without_slash(),
        press: press.get_without_slash(),
        marks: schedule.len(),
        units: schedule.iter().map(|(row, _)| row.units).sum(),
        locations: schedule
            .into_iter()
            .map(|(opening, position)| {
                let anchor = anchors.get(&opening.record).ok_or_else(|| format!("{} is absent from the HTML register", opening.mark))?;
                Ok(Location { opening, html: format!("{}#{anchor}", html.get_without_slash()), position: position.into(), occurrences: job.positions(position).map(Position::from).collect() })
            })
            .collect::<Result<_, Box<dyn Error>>>()?,
    };
    let pdf = PdfOptions { timestamp: timestamp(&project.now), ..PdfOptions::default() };
    let screen = HtmlOptions::default();
    let plan = Plan::new([Output::Pdf { path: reading.clone(), document: (&paged).into(), options: &pdf }, Output::Html { path: html, document: (&web).into(), options: &screen }, Output::Press {
        path: press.clone(),
        document: (Some(&paged.world), &job),
        options: PdfOptions { timestamp: pdf.timestamp, ..PdfOptions::default() },
    }])
    .ok()
    .map_err(|errors| errors.into_nonempty_iter().next().0)?;
    let mut publication = Publication::new(output);
    publication.publish(&plan).errors.into_iter().next().map_or(Ok(()), Err)?;
    publication.sink.write("publication.json", serde_json::to_vec_pretty(&edition)?)?;
    Ok(record)
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

fn main() -> Result<(), Box<dyn Error>> {
    let mut paths = env::args_os().skip(1).map(PathBuf::from);
    let [root, first] = paths.next_chunk().map_err(|_| "survey <technical directory> <revision directory>...")?;
    let mut project = Project::open(root, VirtualPath::new("survey.typ")?, ZonedDateTime::now())?;
    project.revise_files(|files| files.layout("layout"))?;
    let record = publish(&mut project, &first, |row| row.mark == "C-03")?;
    paths.try_for_each(|directory| publish(&mut project, &directory, |row| row.record == record).map(drop))
}
