use core::iter;
use std::collections::HashMap;
use std::io::Cursor;
use std::sync::nonpoison::Mutex;

use ::typst::foundations::{Bytes, Label, Selector};
use ::typst::introspection::DocumentPosition;
use ::typst::layout::{Frame, FrameItem};
use ::typst::model::PagedFormat;
use ::typst::syntax::{FileId, RootedPath, VirtualPath, VirtualRoot};
use ::typst::utils::PicoStr;
use ::typst::visualize::{Image, ImageKind, SvgImage};
use image::ImageDecoder as _;
use image::codecs::png::PngDecoder;
use itertools::{Either, Itertools as _, iproduct};
use merman::svg::export::NativeFontLimits;
use merman::{OperationControl, Renderer, SvgRequest};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_typst::compilation::inputs;
use rasm_typst::export::publication::Publication;
use rasm_typst::export::raster::Raster;
use rasm_typst::export::{Output, Plan};
use rasm_typst::files::Files;
use rasm_typst::{Document, Project, TypstError, diagrams, fonts};
use rayon::iter::{IntoParallelRefIterator as _, ParallelIterator as _};
use serde::{Deserialize, Serialize};
use strum::{IntoStaticStr, VariantArray};
use typst_bundle::{BundleOptions, VirtualFs};
use typst_layout::PagedDocument;

// --- [VALUES] --------------------------------------------------------------------------

const MAIN: &str = "report.typ";
const ORIGINAL: u32 = 1;
const PAGES: [u32; 2] = [4, 400];
const RECORD: &str = "record";
const REVISED: u32 = 2;
const SECTION: &str = "section-record";

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Warmth {
    Cold,
    Incremental,
}

struct Session {
    files: HashMap<FileId, Bytes>,
    revision: Option<(FileId, String)>,
    pages: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Sheet {
    number: u32,
    title: String,
    marks: Vec<String>,
}

struct Ledger {
    project: Project,
    records: Vec<Sheet>,
}

struct Rendition {
    document: Document<PagedDocument>,
    format: PagedFormat,
    options: BundleOptions,
    raster: Raster,
}

struct Chart {
    blocks: Vec<(diagrams::BlockId, String)>,
    files: HashMap<FileId, Bytes>,
    compiler: diagrams::Compiler,
    control: OperationControl,
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn project(files: HashMap<FileId, Bytes>) -> Project { Project::new(file_id(MAIN), Files { overlay: files, ..Files::default() }, must("2026-06-15T12:00:00Z[UTC]".parse())) }

fn file_id(path: &str) -> FileId { RootedPath::new(VirtualRoot::Project, must(VirtualPath::new(path))).intern() }

fn paginated(preamble: &str, sections: Vec<(FileId, Bytes)>) -> HashMap<FileId, Bytes> {
    let includes = sections.iter().format_with("#pagebreak()\n", |(id, _), write| write(&format_args!("#include \"{}\"\n", id.get().vpath().get_without_slash())));
    let main = Bytes::from_string(format!("{preamble}{includes}"));
    iter::once((file_id(MAIN), main)).chain(sections).collect()
}

fn report(pages: u32) -> HashMap<FileId, Bytes> {
    let sections = (1..=pages).map(|page| (section_id(page), Bytes::from_string(section(page, ORIGINAL)))).collect();
    paginated("#set page(width: 612pt, height: 792pt, margin: 36pt)\n#set text(font: \"Libertinus Serif\", size: 10pt)\n", sections)
}

fn section_id(page: u32) -> FileId { file_id(&format!("section-{page}.typ")) }

fn section(page: u32, revision: u32) -> String {
    let schedule = (1..=18_u32)
        .map(|row| {
            let width = 450 + 10 * row;
            let quantity = 1 + (row + page) % 24;
            format!("[W-{page:02}-{row:02}], [{width} mm], [{quantity}], [{}],\n", quantity * width)
        })
        .join("");
    let bars = (1..=8_u32).map(|index| format!("rect(width: 100%, height: {}pt, fill: rgb(\"#416d8d\"), stroke: none),\n", 15 + (index * page + revision) % 90)).join("");
    format!(
        "= Section {page} - Envelope and assembly survey\n\
         Revision {revision}\n\
         #metadata(({page}, {revision})) <{SECTION}>\n\
         Field observations document opening dimensions, masonry tolerances, and coordination clearances. \
         The quantities below identify surveyed openings for design review and procurement.\n\
         == Opening schedule\n\
         #table(columns: (1fr, 1fr, 1fr, 1fr), inset: 3pt, [Mark], [Width], [Quantity], [Total],\n{schedule})\n\
         == Relative survey deviation\n\
         #grid(columns: (1fr, 1fr, 1fr, 1fr, 1fr, 1fr, 1fr, 1fr), gutter: 3pt,\n{bars})\n\
         Reference elevations and tolerances apply to the current survey issue."
    )
}

// --- [OUTPUTS] -------------------------------------------------------------------------

impl Rendition {
    fn request(&self) -> Output<'_> {
        let stem = self.document.world.main.get().vpath();
        match self.format {
            PagedFormat::Pdf => Output::Pdf { path: stem.with_extension("pdf"), document: (&self.document).into(), options: &self.options.pdf },
            PagedFormat::Png => Output::Png { stem: stem.clone(), document: &self.document.output, ranges: None, options: &self.options.png, raster: self.raster },
            PagedFormat::Svg => Output::Svg { stem: stem.clone(), document: &self.document.output, ranges: None, options: &self.options.svg },
        }
    }
}

fn picture(frame: &Frame) -> Option<&Image> {
    frame.items().find_map(|(_, item)| match item {
        FrameItem::Group(group) => picture(&group.frame),
        FrameItem::Image(image, ..) => Some(image),
        _ => None,
    })
}

fn inspect_rendition(rendition: &Rendition, files: &[&Bytes]) -> Result<(), Refused> {
    let pages = rendition.document.output.pages();
    match rendition.format {
        PagedFormat::Pdf => {
            let pdf = lopdf::Document::load_mem(files.first().or_refuse("published PDF")?.as_slice()).or_refuse("PDF parses")?;
            Refused::equal(pdf.get_pages().len(), pages.len(), "published PDF page count")
        }
        PagedFormat::Png => {
            let density = rendition.options.png.pixel_per_pt.get();
            iter::zip(files, pages).try_for_each(|(bytes, page)| {
                let (width, height) = PngDecoder::new(Cursor::new(bytes.as_slice())).or_refuse("PNG header")?.dimensions();
                let size = page.frame.size();
                Refused::equal(f64::from(width), (size.x.to_pt() * density).round(), "published PNG width")?;
                Refused::equal(f64::from(height), (size.y.to_pt() * density).round(), "published PNG height")
            })
        }
        PagedFormat::Svg => {
            let (first, remaining) = files.split_first().or_refuse("published SVG pages")?;
            iter::once(first).chain(remaining.last()).try_for_each(|&bytes| {
                let svg = SvgImage::new(bytes.clone()).map_err(|error| Refused::from(format!("SVG parses: {error:?}")))?;
                Refused::unless(!svg.tree().root().children().is_empty(), "SVG retains vector content")
            })
        }
    }
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    Case::per_call(
        iproduct!(Warmth::VARIANTS, PAGES),
        |(&warmth, count)| Id::new("typst-compile", warmth.into(), Size::new(u64::from(count), "pages")),
        |(&warmth, pages)| {
            let revision = match warmth {
                Warmth::Cold => None,
                Warmth::Incremental => Some((section_id(pages), section(pages, REVISED))),
            };
            Session { files: report(pages), revision, pages }
        },
        |session| {
            comemo::evict(0);
            let project = project(session.files.clone());
            match &session.revision {
                None => Either::Left(project),
                Some((id, source)) => {
                    let mut project = project.into_editor();
                    drop(must(project.compile::<PagedDocument>()));
                    _ = must(project.edit(*id, |previous| previous.replace(source)));
                    Either::Right(project)
                }
            }
        },
        |_, project| {
            let compiled = match &project {
                Either::Left(project) => project.compile::<PagedDocument>(),
                Either::Right(project) => project.compile::<PagedDocument>(),
            };
            (compiled, project)
        },
        |session, (compiled, _)| {
            fn content(frame: &Frame) -> (usize, usize) {
                frame
                    .items()
                    .map(|(_, item)| match item {
                        FrameItem::Group(group) => content(&group.frame),
                        FrameItem::Text(_) => (1, 0),
                        FrameItem::Shape(..) => (0, 1),
                        _ => (0, 0),
                    })
                    .fold((0, 0), |(text, shapes), (more_text, more_shapes)| (text + more_text, shapes + more_shapes))
            }
            let document = compiled.as_ref().or_refuse("typst compile")?;
            let page_count = session.pages;
            Refused::equal(document.output.pages().len(), usize::try_from(page_count).or_refuse("page count fits")?, "compiled page count")?;
            let found = Selector::Label(Label::new(PicoStr::intern(SECTION)).or_refuse("section label")?);
            let records = document.query_iter::<(u32, u32)>(&found).collect::<Result<Vec<_>, _>>().or_refuse("section records")?;
            let last = session.revision.as_ref().map_or(ORIGINAL, |_| REVISED);
            let expected = (1..page_count).map(|page| (page, ORIGINAL)).chain([(page_count, last)]);
            Refused::unless(records.iter().map(|record| record.value).eq(expected), "every section and its revision reach the layout")?;
            Refused::unless(
                iter::zip(&records, 1..).all(|(record, page)| matches!(record.position, Some(DocumentPosition::Paged(position)) if position.page.get() == page)),
                "each section is located on its page",
            )?;
            Refused::unless(
                document.output.pages().iter().all(|page| {
                    let (text, shapes) = content(&page.frame);
                    text >= 72 && shapes >= 8
                }),
                "each page keeps its schedule rows and survey bars",
            )?;
            Ok(digest(records.iter().flat_map(|record| {
                let (page, revision) = record.value;
                [page.to_le_bytes(), revision.to_le_bytes()]
            })))
        },
    )
    .map(Case::pooled)
    .chain(batches())
    .chain(
        Case::consumed_per_call(
            iproduct!([(PagedFormat::Pdf, "pdf"), (PagedFormat::Png, "png"), (PagedFormat::Svg, "svg")], PAGES),
            |((_, format), count)| Id::new("typst-export", format, Size::new(u64::from(count), "pages")),
            |((format, _), count)| Rendition { document: must(project(report(count)).compile::<PagedDocument>()), format, options: BundleOptions::default(), raster: Raster::default() },
            |_| Publication::new(Mutex::<VirtualFs>::default()),
            |rendition, mut publication| Plan::new([rendition.request()]).map(|plan| (publication.publish(&plan), publication)),
            |rendition, exported| {
                let (report, mut publication) = exported.ok().map_err(Refused::joining("typst export"))?;
                report.errors.is_empty().then_some(()).ok_or_else(|| Refused::joined("every file exports", report.errors.iter().map(std::error::Report::new)))?;
                let expected = match rendition.format {
                    PagedFormat::Pdf => 1,
                    PagedFormat::Png | PagedFormat::Svg => rendition.document.output.pages().len(),
                };
                Refused::equal(report.written.len(), expected, "one file per document or page")?;
                let plan = Plan::new([rendition.request()]).ok().map_err(Refused::joining("typst export rerun"))?;
                let rerun = publication.publish(&plan);
                Refused::unless(rerun.retired.is_empty() && rerun.written.is_empty() && rerun.errors.is_empty(), "a rerun with the prior cache writes nothing")?;
                let sink = &*publication.sink.lock();
                let files = plan.entries().map(|entry| sink.get(entry.path).or_refuse("file exists at its planned path")).collect::<Result<Vec<_>, _>>()?;
                inspect_rendition(rendition, &files)?;
                Ok(digest(files.into_iter().map(Bytes::as_slice)))
            },
        )
        .map(Case::pooled),
    )
    .chain(
        Case::per_call(
            [2_u32, 200],
            |count| Id::new("typst-diagrams", "mermaid", Size::new(u64::from(count), "diagrams")),
            |count| {
                let blocks = (1..=count)
                    .map(|diagram| {
                        let file = file_id(&format!("diagram-{diagram}.typ"));
                        let source = format!("flowchart LR\n  A{diagram}[Bay {diagram}] --> B{diagram}[Column {diagram}]\n  B{diagram} --> C{diagram}[Footing {diagram}]");
                        (diagrams::BlockId { file, index: 0 }, source)
                    })
                    .collect::<Vec<_>>();
                let sections = iter::zip(&blocks, 1..).map(|((block, source), diagram)| (block.file, Bytes::from_string(format!("= Bay {diagram}\n```mermaid\n{source}\n```\n")))).collect();
                let files = paginated("#show: sys.mermaid\n#set page(width: 420pt, height: 297pt, margin: 24pt)\n", sections);
                let control = OperationControl::new();
                Chart {
                    blocks,
                    files,
                    compiler: diagrams::Compiler::new(
                        Renderer::new(),
                        must(diagrams::svg_request(&fonts::embedded(), ["Libertinus Serif"], SvgRequest::default(), NativeFontLimits::default(), &control)),
                    ),
                    control,
                }
            },
            |chart| (project(chart.files.clone()), chart.compiler.clone()),
            |chart, (project, mut compiler)| compiler.compile::<PagedDocument>(&project, &chart.control),
            |chart, compilation| {
                let document = &compilation.output.as_ref().or_refuse("diagram compile")?.output;
                compilation.errors.is_empty().then_some(()).ok_or_else(|| Refused::joined("every diagram renders", compilation.errors.iter().map(std::error::Report::new)))?;
                Refused::equal(compilation.evidence.len(), chart.blocks.len(), "one evidence record per diagram")?;
                let rendered = compilation.evidence.iter().map(|(id, output)| (*id, output.svg().as_bytes())).collect::<HashMap<_, _>>();
                Refused::equal(document.pages().len(), chart.blocks.len(), "one page per diagram")?;
                iter::zip(document.pages(), &chart.blocks).try_for_each(|(page, (block, source))| {
                    let svg = rendered.get(block).or_refuse("diagram retains its block identity")?;
                    let image = picture(&page.frame).or_refuse("page contains its diagram")?;
                    Refused::unless(
                        image.alt() == Some(source.as_str()) && matches!(image.kind(), ImageKind::Svg(image) if image.data().as_slice() == *svg),
                        "the page places its rendered vector with source alternative text",
                    )
                })?;
                Ok(digest(compilation.evidence.iter().map(|(_, output)| output.svg().as_bytes())))
            },
        )
        .map(Case::pooled),
    )
}

fn batches() -> impl Iterator<Item = Case> {
    const COUNTS: [u32; 2] = [16, 1_600];

    fn ledger(count: u32) -> Ledger {
        Ledger {
            project: project(HashMap::from([(
                file_id(MAIN),
                Bytes::from_string(format!(
                    "\
#set page(width: 420pt, height: 297pt, margin: 24pt)
#set text(font: \"Libertinus Serif\", size: 9pt)
#let record = sys.inputs
#metadata(record) <{RECORD}>
= Sheet #record.number - #record.title
#table(columns: 4, ..record.marks.map(mark => [#mark]))
",
                )),
            )])),
            records: (1..=count).map(|number| Sheet { number, title: format!("Facade bay {number}"), marks: (1..=12).map(|mark| format!("W-{number:04}-{mark:02}")).collect() }).collect(),
        }
    }

    fn render(ledger: &Ledger) -> Box<[(u32, Result<Document<PagedDocument>, TypstError>)]> {
        ledger
            .records
            .par_iter()
            .map_init(
                || {
                    ledger.project.records::<PagedDocument, &Sheet>(|project, &record| {
                        project.set_inputs(inputs(record)?);
                        Ok(())
                    })
                },
                |compile, record| compile(record),
            )
            .map(|(record, output)| (record.number, output))
            .collect()
    }

    fn inspect(ledger: &Ledger, compiled: &[(u32, Result<Document<PagedDocument>, TypstError>)]) -> Result<u64, Refused> {
        Refused::equal(compiled.len(), ledger.records.len(), "one document per record")?;
        let found = Selector::Label(Label::new(PicoStr::intern(RECORD)).or_refuse("record label")?);
        let titles = iter::zip(compiled, &ledger.records)
            .map(|((number, result), record)| {
                Refused::equal(*number, record.number, "batch preserves the input identity")?;
                let document = result.as_ref().or_refuse("record compile")?;
                let mut queried = document.query_iter::<Sheet>(&found);
                Refused::equal(queried.len(), 1, "one metadata record per page")?;
                let observed = queried.next().or_refuse("sheet metadata")?.or_refuse("record values")?;
                Refused::unless(
                    document.output.pages().len() == 1 && observed.value == *record && matches!(observed.position, Some(DocumentPosition::Paged(position)) if position.page.get() == 1),
                    "each page's metadata holds its record",
                )?;
                Ok(observed.value.title)
            })
            .collect::<Result<Vec<_>, Refused>>()?;
        Ok(digest(titles.iter().map(String::as_bytes)))
    }

    Case::new(COUNTS, |count| Id::new("typst-records", "default", Size::new(u64::from(count), "records")), ledger, render, |ledger, results| inspect(ledger, results))
        .chain(Case::per_call(
            COUNTS,
            |count| Id::new("typst-records", "cold", Size::new(u64::from(count), "records")),
            ledger,
            |_| comemo::evict(0),
            |ledger, ()| render(ledger),
            |ledger, results| inspect(ledger, results),
        ))
        .map(Case::pooled)
}
