use core::iter;
use std::collections::HashMap;
use std::sync::Arc;

use ::typst::Features;
use ::typst::foundations::Bytes;
use ::typst::layout::{Frame, FrameItem};
use ::typst::model::PagedFormat;
use ::typst::syntax::{FileId, RootedPath, Source, VirtualPath, VirtualRoot};
use indexmap::IndexMap;
use itertools::{Itertools as _, iproduct};
use merman::{OperationControl, Renderer, SvgRequest};
use merman_export::NativeFontLimits;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_typst::compilation::{compile, query, selector};
use rasm_typst::export::{Raster, paged};
use rasm_typst::files::Files;
use rasm_typst::{Project, diagrams};
use rayon::iter::ParallelIterator as _;
use serde::{Deserialize, Serialize};
use strum::{IntoStaticStr, VariantArray};
use typst_bundle::BundleOptions;
use typst_kit::fonts::FontStore;
use typst_layout::PagedDocument;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Warmth {
    Cold,
    Incremental,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PAGES: [u32; 2] = [4, 400];
const MAIN: &str = "report.typ";
const ORIGINAL: u32 = 1;
const REVISED: u32 = 2;
const SECTION: &str = "<section-record>";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Sheet {
    number: u32,
    title: String,
    marks: Vec<String>,
}

struct Session {
    files: HashMap<FileId, Bytes>,
    revision: Option<(FileId, Bytes)>,
    pages: u32,
    fonts: Arc<FontStore>,
}

struct Ledger {
    project: Project,
    records: Vec<Sheet>,
}

struct Rendition {
    document: PagedDocument,
    project: Project,
    format: PagedFormat,
    options: BundleOptions,
    raster: Raster,
}

struct Chart {
    blocks: Vec<FileId>,
    files: HashMap<FileId, Bytes>,
    renderer: Renderer,
    request: SvgRequest,
    control: OperationControl,
    fonts: Arc<FontStore>,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn file_id(path: &str) -> FileId { RootedPath::new(VirtualRoot::Project, must(VirtualPath::new(path))).intern() }

fn section_id(page: u32) -> FileId { file_id(&format!("section-{page}.typ")) }

fn paginated(preamble: &str, sections: Vec<(FileId, Bytes)>) -> HashMap<FileId, Bytes> {
    let includes = sections.iter().format_with("#pagebreak()\n", |(id, _), write| write(&format_args!("#include \"{}\"\n", id.vpath().get_without_slash())));
    let main = Bytes::from_string(format!("{preamble}{includes}"));
    iter::once((file_id(MAIN), main)).chain(sections).collect()
}

fn report(pages: u32) -> HashMap<FileId, Bytes> {
    let sections = (1..=pages).map(|page| (section_id(page), Bytes::from_string(section(page, ORIGINAL)))).collect();
    paginated("#set page(width: 612pt, height: 792pt, margin: 36pt)\n#set text(font: \"Libertinus Serif\", size: 10pt)\n", sections)
}

fn font_store() -> Arc<FontStore> {
    let mut store = FontStore::new();
    store.extend(typst_kit::fonts::embedded());
    Arc::new(store)
}

fn project(fonts: Arc<FontStore>, files: HashMap<FileId, Bytes>) -> Project {
    must(Project::new(
        &HashMap::<String, String>::new(),
        Features::default(),
        fonts,
        Files { overlay: files, ..Files::default() },
        must(VirtualPath::new(MAIN)),
        must("2026-06-15T12:00:00Z[UTC]".parse()),
    ))
}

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
         #metadata(({page}, {revision})) {SECTION}\n\
         Field observations document opening dimensions, masonry tolerances, and coordination clearances. \
         The quantities below identify surveyed openings for design review and procurement.\n\
         == Opening schedule\n\
         #table(columns: (1fr, 1fr, 1fr, 1fr), inset: 3pt, [Mark], [Width], [Quantity], [Total],\n{schedule})\n\
         == Relative survey deviation\n\
         #grid(columns: (1fr, 1fr, 1fr, 1fr, 1fr, 1fr, 1fr, 1fr), gutter: 3pt,\n{bars})\n\
         Reference elevations and tolerances apply to the current survey issue."
    )
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    Case::per_call(
        iproduct!(Warmth::VARIANTS, PAGES),
        |(&warmth, count)| Id::new("typst-compile", warmth.into(), Size::new(u64::from(count), "pages")),
        |(&warmth, pages)| {
            let revision = match warmth {
                Warmth::Cold => None,
                Warmth::Incremental => Some((section_id(pages), Bytes::from_string(section(pages, REVISED)))),
            };
            Session { files: report(pages), revision, pages, fonts: font_store() }
        },
        |session| {
            comemo::evict(0);
            let mut project = project(session.fonts.clone(), session.files.clone());
            match &session.revision {
                None => project,
                Some((id, source)) => {
                    drop(must(compile::<PagedDocument>(&project)));
                    drop(project.files.loader_mut().overlay.insert(*id, source.clone()));
                    project.files.reset();
                    project
                }
            }
        },
        |_, project| (compile::<PagedDocument>(&project), project),
        |session, (compiled, project)| {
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
            let document = &compiled.as_ref().or_refuse("typst compile")?.output;
            let page_count = session.pages;
            Refused::equal(document.pages().len(), usize::try_from(page_count).or_refuse("page count fits")?, "compiled page count")?;
            let found = selector(project, SECTION).or_refuse("section selector")?;
            let records = query::<PagedDocument, (u32, u32)>(document, &found).ok().map_err(Refused::joining("section records"))?;
            let last = session.revision.as_ref().map_or(ORIGINAL, |_| REVISED);
            let expected = (1..page_count).map(|page| (page, ORIGINAL)).chain([(page_count, last)]);
            Refused::unless(records.iter().map(|&(_, record)| record).eq(expected), "every section and its revision reach the layout")?;
            Refused::unless(
                document.pages().iter().all(|page| {
                    let (text, shapes) = content(&page.frame);
                    text >= 72 && shapes >= 8
                }),
                "each page keeps its schedule rows and survey bars",
            )?;
            Ok(digest(records.iter().flat_map(|&(_, (page, revision))| [page.to_le_bytes(), revision.to_le_bytes()])))
        },
    )
    .map(Case::pooled)
    .chain(
        Case::new(
            [16_u32, 1_600],
            |count| Id::new("typst-records", "default", Size::new(u64::from(count), "records")),
            |count| Ledger {
                project: project(
                    font_store(),
                    HashMap::from([(
                        file_id(MAIN),
                        Bytes::from_string(
                            "\
#set page(width: 420pt, height: 297pt, margin: 24pt)
#set text(font: \"Libertinus Serif\", size: 9pt)
#let record = sys.inputs
#metadata(record) <record>
= Sheet #record.number - #record.title
#table(columns: 4, ..record.marks.map(mark => [#mark]))
",
                        ),
                    )]),
                ),
                records: (1..=count).map(|number| Sheet { number, title: format!("Facade bay {number}"), marks: (1..=12).map(|mark| format!("W-{number:04}-{mark:02}")).collect() }).collect(),
            },
            |ledger| ledger.project.compile_records::<PagedDocument, _>(&ledger.records),
            |ledger, compiled| {
                Refused::equal(compiled.len(), ledger.records.len(), "one document per record")?;
                let found = selector(&ledger.project, "<record>").or_refuse("record selector")?;
                iter::zip(compiled, &ledger.records).try_for_each(|(result, record)| {
                    let document = &result.as_ref().or_refuse("record compile")?.output;
                    let queried = query::<PagedDocument, Sheet>(document, &found).ok().map_err(Refused::joining("record metadata"))?;
                    Refused::unless(document.pages().len() == 1 && matches!(queried.as_array::<1>(), Some([(_, sheet)]) if sheet == record), "each page's metadata holds its record")
                })?;
                Ok(digest(ledger.records.iter().map(|record| record.title.as_bytes())))
            },
        )
        .map(Case::pooled),
    )
    .chain(
        Case::per_call(
            iproduct!([(PagedFormat::Pdf, "pdf"), (PagedFormat::Png, "png"), (PagedFormat::Svg, "svg")], PAGES),
            |((_, format), count)| Id::new("typst-export", format, Size::new(u64::from(count), "pages")),
            |((format, _), count)| {
                let project = project(font_store(), report(count));
                Rendition { document: must(compile::<PagedDocument>(&project)).output, project, format, options: BundleOptions::default(), raster: Raster::default() }
            },
            |_| IndexMap::new(),
            |rendition, prior| {
                paged(&rendition.project, &rendition.document, rendition.format, &rendition.options, &rendition.raster, &prior)
                    .ok()
                    .map(|export| (export.cache, export.files.collect::<Result<Vec<_>, _>>()))
            },
            |rendition, exported| {
                let (cache, files) = exported.as_ref().map_err(Refused::joining("typst export"))?;
                let files = files.as_ref().or_refuse("typst export files")?;
                let expected = match rendition.format {
                    PagedFormat::Pdf => 1,
                    PagedFormat::Png | PagedFormat::Svg => rendition.document.pages().len(),
                };
                Refused::equal(files.len(), expected, "one file per document or page")?;
                let rerun = paged(&rendition.project, &rendition.document, rendition.format, &rendition.options, &rendition.raster, cache).ok().map_err(Refused::joining("typst export rerun"))?;
                Refused::unless(rerun.removed.is_empty() && rerun.files.count() == 0, "a rerun with the prior cache writes nothing")?;
                Ok(digest(files.iter().map(|file| file.bytes.as_slice())))
            },
        )
        .map(Case::pooled),
    )
    .chain(
        Case::per_call(
            [2_u32, 200],
            |count| Id::new("typst-diagrams", "mermaid", Size::new(u64::from(count), "diagrams")),
            |count| {
                let (sections, blocks): (Vec<_>, Vec<_>) = (1..=count)
                    .map(|diagram| {
                        let text =
                            format!("= Bay {diagram}\n```mermaid\nflowchart LR\n  A{diagram}[Bay {diagram}] --> B{diagram}[Column {diagram}]\n  B{diagram} --> C{diagram}[Footing {diagram}]\n```\n");
                        let id = file_id(&format!("diagram-{diagram}.typ"));
                        let blocks = diagrams::blocks(&Source::new(id, text.clone()));
                        ((id, Bytes::from_string(text)), blocks)
                    })
                    .unzip();
                let files = paginated("#import \"report.mermaid.typ\": mermaid\n#show: mermaid\n#set page(width: 420pt, height: 297pt, margin: 24pt)\n", sections);
                let (control, fonts) = (OperationControl::new(), font_store());
                Chart {
                    blocks: blocks.into_iter().flatten().map(|(block, _)| block).collect(),
                    files,
                    renderer: Renderer::new(),
                    request: must(diagrams::svg_request(&fonts, ["Libertinus Serif"], SvgRequest::default(), NativeFontLimits::default(), &control)),
                    control,
                    fonts,
                }
            },
            |chart| project(chart.fonts.clone(), chart.files.clone()),
            |chart, mut project| (diagrams::compile::<PagedDocument, _>(&mut project, &chart.renderer, &chart.request, &chart.control), project),
            |chart, (compilation, project)| {
                let document = &compilation.output.as_ref().or_refuse("diagram compile")?.output;
                compilation.errors.is_empty().then_some(()).ok_or_else(|| Refused::joined("every diagram renders", compilation.errors.iter().map(std::error::Report::new)))?;
                Refused::equal(compilation.evidence.len(), chart.blocks.len(), "each block renders once")?;
                let rendered = &project.files.loader().diagrams;
                Refused::unless(chart.blocks.iter().all(|id| rendered.contains_key(id)), "every block id settles within two passes")?;
                Refused::equal(document.pages().len(), chart.blocks.len(), "one page per diagram")?;
                Ok(digest(chart.blocks.iter().map(|id| id.vpath().get_with_slash().as_bytes())))
            },
        )
        .map(Case::pooled),
    )
}
