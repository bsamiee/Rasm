use core::iter;
use std::collections::HashMap;
use std::sync::{Arc, LazyLock};

use ::typst::Features;
use ::typst::diag::Warned;
use ::typst::foundations::Bytes;
use ::typst::layout::{Frame, FrameItem};
use ::typst::model::PagedFormat;
use ::typst::syntax::{FileId, RootedPath, Source, VirtualPath, VirtualRoot};
use indexmap::IndexMap;
use itertools::{Itertools as _, iproduct};
use merman::svg::export::NativeFontLimits;
use merman::{OperationControl, Renderer, SvgRequest};
use nonempty_collections::NEVec;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_typst::diagrams::{self, Compilation};
use rasm_typst::{File, Files, Project, Raster, TypesetError, compile, compile_records, paged, query, selector};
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

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Format {
    Pdf,
    Png,
    Svg,
}

impl Format {
    const fn target(self) -> PagedFormat {
        match self {
            Self::Pdf => PagedFormat::Pdf,
            Self::Png => PagedFormat::Png,
            Self::Svg => PagedFormat::Svg,
        }
    }

    const fn files(self, pages: usize) -> usize {
        match self {
            Self::Pdf => 1,
            Self::Png | Self::Svg => pages,
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PAGES: [u32; 2] = [4, 40];
const RECORDS: [u32; 2] = [16, 1_024];
const DIAGRAMS: [u32; 2] = [4, 64];
const MAIN: &str = "report.typ";
const NOW: &str = "2026-06-15T12:00:00Z[UTC]";
const FAMILY: &str = "Libertinus Serif";
const ORIGINAL: u32 = 1;
const REVISED: u32 = 2;
const MARKS: u32 = 12;
const SECTION: &str = "<section-record>";
const RECORD: &str = "<record>";
const LEDGER: &str = "\
#set page(width: 420pt, height: 297pt, margin: 24pt)
#set text(font: \"Libertinus Serif\", size: 9pt)
#let record = sys.inputs
#metadata(record) <record>
= Sheet #record.number - #record.title
#table(columns: 4, ..record.marks.map(mark => [#mark]))
";
static FONTS: LazyLock<Arc<FontStore>> = LazyLock::new(|| {
    let mut store = FontStore::new();
    store.extend(typst_kit::fonts::embedded());
    Arc::new(store)
});

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Sheet {
    number: u32,
    title: String,
    marks: Vec<String>,
}

struct Report {
    files: HashMap<FileId, Bytes>,
    revised: Bytes,
    last: FileId,
    pages: u32,
}

impl Report {
    fn new(pages: u32) -> Self {
        let main = [
            "#set page(width: 612pt, height: 792pt, margin: 36pt)\n#set text(font: \"Libertinus Serif\", size: 10pt)\n",
            &(1..=pages).map(|page| format!("#include \"section-{page}.typ\"\n")).join("#pagebreak()\n"),
        ]
        .concat();
        let sections = (1..=pages).map(|page| (section_id(page), Bytes::from_string(section(page, ORIGINAL))));
        Self {
            files: iter::once((file_id(MAIN), Bytes::from_string(main))).chain(sections).collect(),
            revised: Bytes::from_string(section(pages, REVISED)),
            last: section_id(pages),
            pages,
        }
    }

    fn project(&self) -> Project { project(self.files.clone()) }

    fn edited(&self) -> Project {
        let mut project = self.project();
        _ = must(compile::<PagedDocument>(&project));
        project.files.loader_mut().overlay.insert(self.last, self.revised.clone());
        project.files.reset();
        project
    }

    fn records(&self, warmth: Warmth) -> Vec<(u32, u32)> {
        (1..=self.pages)
            .map(|page| match (warmth, page == self.pages) {
                (Warmth::Incremental, true) => (page, REVISED),
                (Warmth::Cold, _) | (Warmth::Incremental, false) => (page, ORIGINAL),
            })
            .collect()
    }
}

struct Session {
    report: Arc<Report>,
    warmth: Warmth,
    project: Project,
}

impl Clone for Session {
    fn clone(&self) -> Self { Self::staged(Arc::clone(&self.report), self.warmth) }
}

impl Session {
    fn staged(report: Arc<Report>, warmth: Warmth) -> Self {
        comemo::evict(0);
        let project = match warmth {
            Warmth::Cold => report.project(),
            Warmth::Incremental => report.edited(),
        };
        Self { report, warmth, project }
    }

    fn laid_out(&self, compiled: &Result<Warned<PagedDocument>, TypesetError>) -> Result<u64, Refused> {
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
        Refused::equal(document.pages().len(), usize::try_from(self.report.pages).or_refuse("page count fits")?, "compiled page count")?;
        let found = selector(&self.project, SECTION).or_refuse("section selector")?;
        let records = query::<PagedDocument, (u32, u32)>(document, &found).ok().map_err(|errors| errors.iter().join("\n")).or_refuse("section records")?;
        let records = records.into_iter().map(|(_, record)| record).collect::<Vec<_>>();
        Refused::unless(records == self.report.records(self.warmth), "every section and its revision reach the layout")?;
        Refused::unless(
            document.pages().iter().all(|page| {
                let (text, shapes) = content(&page.frame);
                text >= 72 && shapes >= 8
            }),
            "each page keeps its schedule rows and survey bars",
        )?;
        Ok(digest(records.iter().map(|&(page, revision)| [page.to_le_bytes(), revision.to_le_bytes()].concat())))
    }
}

struct Ledger {
    project: Project,
    records: Vec<Sheet>,
}

impl Ledger {
    fn new(count: u32) -> Self {
        Self {
            project: project(HashMap::from([(file_id(MAIN), Bytes::from_string(LEDGER.to_owned()))])),
            records: (1..=count)
                .map(|number| Sheet { number, title: format!("Facade bay {number}"), marks: (1..=MARKS).map(|mark| format!("W-{number:04}-{mark:02}")).collect() })
                .collect(),
        }
    }

    fn compiled(&self) -> Vec<Result<Warned<PagedDocument>, TypesetError>> { compile_records::<PagedDocument, _, _, _>(&self.project, &self.records) }

    fn matched(&self, compiled: &[Result<Warned<PagedDocument>, TypesetError>]) -> Result<u64, Refused> {
        Refused::equal(compiled.len(), self.records.len(), "one document per record")?;
        let found = selector(&self.project, RECORD).or_refuse("record selector")?;
        iter::zip(compiled, &self.records).try_for_each(|(result, record)| {
            let document = &result.as_ref().or_refuse("record compile")?.output;
            let queried = query::<PagedDocument, Sheet>(document, &found).ok().map_err(|errors| errors.iter().join("\n")).or_refuse("record metadata")?;
            Refused::unless(document.pages().len() == 1 && matches!(queried.as_slice(), [(_, sheet)] if sheet == record), "each page's metadata holds its record")
        })?;
        Ok(digest(self.records.iter().map(|record| record.title.as_bytes())))
    }
}

struct Rendition {
    project: Project,
    document: PagedDocument,
    format: Format,
    options: BundleOptions,
    raster: Raster,
    prior: IndexMap<VirtualPath, u128>,
}

impl Rendition {
    fn new(format: Format, pages: u32) -> Self {
        let project = Report::new(pages).project();
        Self { document: must(compile::<PagedDocument>(&project)).output, project, format, options: BundleOptions::default(), raster: Raster::default(), prior: IndexMap::new() }
    }

    fn exported(&self) -> Result<(IndexMap<VirtualPath, u128>, Result<Vec<File>, TypesetError>), NEVec<TypesetError>> {
        paged(&self.project, &self.document, self.format.target(), &self.options, &self.raster, &self.prior).ok().map(|export| (export.cache, export.files.collect()))
    }

    fn unchanged(&self, exported: &Result<(IndexMap<VirtualPath, u128>, Result<Vec<File>, TypesetError>), NEVec<TypesetError>>) -> Result<u64, Refused> {
        let (cache, files) = exported.as_ref().map_err(|errors| errors.iter().join("\n")).or_refuse("typst export")?;
        let files = files.as_ref().or_refuse("typst export files")?;
        Refused::equal(files.len(), self.format.files(self.document.pages().len()), "one file per document or page")?;
        let rerun = paged(&self.project, &self.document, self.format.target(), &self.options, &self.raster, cache).ok().map_err(|errors| errors.iter().join("\n")).or_refuse("typst export rerun")?;
        Refused::unless(rerun.removed.is_empty() && rerun.files.count() == 0, "a rerun with the prior cache writes nothing")?;
        Ok(digest(files.iter().map(|file| file.bytes.as_slice())))
    }
}

struct Chart {
    files: HashMap<FileId, Bytes>,
    blocks: Vec<FileId>,
    renderer: Renderer,
    request: SvgRequest,
    control: OperationControl,
}

impl Chart {
    fn charting(count: u32) -> Charting {
        let main = [
            "#import \"report.mermaid.typ\": mermaid\n#show: mermaid\n#set page(width: 420pt, height: 297pt, margin: 24pt)\n",
            &(1..=count).map(|diagram| format!("#include \"diagram-{diagram}.typ\"\n")).join("#pagebreak()\n"),
        ]
        .concat();
        let sections = (1..=count)
            .map(|diagram| {
                let text = format!("= Bay {diagram}\n```mermaid\nflowchart LR\n  A{diagram}[Bay {diagram}] --> B{diagram}[Column {diagram}]\n  B{diagram} --> C{diagram}[Footing {diagram}]\n```\n");
                (file_id(&format!("diagram-{diagram}.typ")), text)
            })
            .collect::<Vec<_>>();
        let control = OperationControl::new();
        let chart = Self {
            blocks: sections.iter().flat_map(|(id, text)| diagrams::blocks(&Source::new(*id, text.clone()))).map(|(id, _)| id).collect(),
            files: iter::once((file_id(MAIN), main)).chain(sections).map(|(id, text)| (id, Bytes::from_string(text))).collect(),
            renderer: Renderer::new(),
            request: must(diagrams::svg_request(&FONTS, [FAMILY], SvgRequest::default(), NativeFontLimits::default(), &control)),
            control,
        };
        Charting { project: chart.project(), chart: Arc::new(chart) }
    }

    fn project(&self) -> Project { project(self.files.clone()) }
}

struct Charting {
    chart: Arc<Chart>,
    project: Project,
}

impl Clone for Charting {
    fn clone(&self) -> Self { Self { chart: Arc::clone(&self.chart), project: self.chart.project() } }
}

impl Charting {
    fn settled(&self, compilation: &Compilation<PagedDocument>) -> Result<u64, Refused> {
        let document = &compilation.output.as_ref().or_refuse("diagram compile")?.output;
        Refused::unless(compilation.errors.is_empty(), "every diagram renders")?;
        Refused::equal(compilation.evidence.len(), self.chart.blocks.len(), "each block renders once")?;
        let rendered = &self.project.files.loader().diagrams;
        Refused::unless(self.chart.blocks.iter().all(|id| rendered.contains_key(id)), "every block id settles within two passes")?;
        Refused::equal(document.pages().len(), self.chart.blocks.len(), "one page per diagram")?;
        Ok(digest(self.chart.blocks.iter().map(|id| id.vpath().get_with_slash().as_bytes())))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn file_id(path: &str) -> FileId { RootedPath::new(VirtualRoot::Project, must(VirtualPath::new(path))).intern() }

fn section_id(page: u32) -> FileId { file_id(&format!("section-{page}.typ")) }

fn project(files: HashMap<FileId, Bytes>) -> Project {
    must(Project::new(
        &HashMap::<String, String>::new(),
        Features::default(),
        Arc::clone(&FONTS),
        Files { overlay: files, ..Files::default() },
        must(VirtualPath::new(MAIN)),
        must(NOW.parse()),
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

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let pages = |count: u32| (Size::new(u64::from(count), "pages"), Throughput::Elements(u64::from(count)));
    iproduct!(Warmth::VARIANTS, PAGES)
        .map(move |(&warmth, count)| {
            let (size, throughput) = pages(count);
            Case::mutating(
                Id::new("typst-compile", warmth.into(), size),
                throughput,
                move || Session::staged(Arc::new(Report::new(count)), warmth),
                |session: &mut Session| compile::<PagedDocument>(&session.project),
                Session::laid_out,
            )
            .pooled()
        })
        .chain(RECORDS.into_iter().map(|count| {
            Case::new(
                Id::new("typst-records", "default", Size::new(u64::from(count), "records")),
                Throughput::Elements(u64::from(count)),
                move || Ledger::new(count),
                Ledger::compiled,
                |ledger, compiled| ledger.matched(compiled),
            )
            .pooled()
        }))
        .chain(iproduct!(Format::VARIANTS, PAGES).map(move |(&format, count)| {
            let (size, throughput) = pages(count);
            Case::new(Id::new("typst-export", format.into(), size), throughput, move || Rendition::new(format, count), Rendition::exported, Rendition::unchanged).pooled()
        }))
        .chain(DIAGRAMS.into_iter().map(|count| {
            Case::mutating(
                Id::new("typst-diagrams", "mermaid", Size::new(u64::from(count), "diagrams")),
                Throughput::Elements(u64::from(count)),
                move || Chart::charting(count),
                |charting: &mut Charting| diagrams::compile::<PagedDocument, _>(&mut charting.project, &charting.chart.renderer, &charting.chart.request, &charting.chart.control),
                Charting::settled,
            )
            .pooled()
        }))
}
