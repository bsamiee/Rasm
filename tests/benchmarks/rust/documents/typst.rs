use core::cell::OnceCell;
use core::num::{ParseIntError, TryFromIntError};
use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use ::typst::Features;
use ::typst::foundations::Bytes;
use ::typst::layout::{Frame, FrameItem};
use ::typst::model::PagedFormat;
use ::typst::syntax::{FileId, PathError, RootedPath, VirtualPath, VirtualRoot};
use indexmap::IndexMap;
use itertools::Itertools as _;
use nonempty_collections::NEVec;
use rasm_bench::{BenchError, assert_digest, digest_chunks, must};
use rasm_pdf::{Document, PdfError};
use rasm_typst::{File, Files, Project, Raster, TypesetError, compile, paged, query, selector};
use rayon::iter::ParallelIterator as _;
use typst_bundle::BundleOptions;
use typst_kit::fonts::FontStore;
use typst_layout::PagedDocument;

use crate::Runner;

// --- [MODELS] --------------------------------------------------------------------------

struct Report {
    pages: u32,
    fonts: Arc<FontStore>,
    original: HashMap<FileId, Bytes>,
    updated: Bytes,
    last: FileId,
}

impl Report {
    fn new(pages: u32) -> Result<Self, TypstBenchError> {
        let mut fonts = FontStore::new();
        fonts.extend(typst_kit::fonts::embedded());
        let main = [
            "#set page(width: 612pt, height: 792pt, margin: 36pt)\n#set text(font: \"Libertinus Serif\", size: 10pt)\n",
            &(1..=pages).map(|page| format!("#include \"section-{page}.typ\"\n")).collect::<Vec<_>>().join("#pagebreak()\n"),
        ]
        .concat();
        let file_id = |path: &str| -> Result<FileId, TypstBenchError> { Ok(RootedPath::new(VirtualRoot::Project, VirtualPath::new(path)?).intern()) };
        let section = |page: u32, revision: u32| {
            let schedule = (1..=18_u32)
                .format_with("", |row, emit| {
                    let width = 450 + 10 * row;
                    let quantity = 1 + (row + page).rem_euclid(24);
                    emit(&format_args!("[W-{page:02}-{row:02}], [{width} mm], [{quantity}], [{}],\n", quantity * width))
                })
                .to_string();
            let bars = (1..=8_u32)
                .format_with("", |index, emit| {
                    let height = 15 + (index * page + revision).rem_euclid(90);
                    emit(&format_args!("rect(width: 100%, height: {height}pt, fill: rgb(\"#416d8d\"), stroke: none),\n"))
                })
                .to_string();
            format!(
                concat!(
                    "= Section {page} - Envelope and assembly survey\n",
                    "Revision {revision}\n",
                    "#metadata(({page}, {revision})) <section-record>\n",
                    "Field observations document opening dimensions, masonry tolerances, and coordination clearances. ",
                    "The quantities below identify surveyed openings for design review and procurement.\n",
                    "== Opening schedule\n",
                    "#table(columns: (1fr, 1fr, 1fr, 1fr), inset: 3pt, [Mark], [Width], [Quantity], [Total],\n{schedule})\n",
                    "== Relative survey deviation\n",
                    "#grid(columns: (1fr, 1fr, 1fr, 1fr, 1fr, 1fr, 1fr, 1fr), gutter: 3pt,\n{bars})\n",
                    "Reference elevations and tolerances apply to the current survey issue."
                ),
                page = page,
                revision = revision,
                schedule = schedule,
                bars = bars,
            )
        };
        let file = |page| file_id(&format!("section-{page}.typ"));
        let original = core::iter::once(Ok((file_id("report.typ")?, Bytes::from_string(main))))
            .chain((1..=pages).map(|page| Ok((file(page)?, Bytes::from_string(section(page, 1))))))
            .collect::<Result<HashMap<_, _>, TypstBenchError>>()?;
        Ok(Self { pages, fonts: Arc::new(fonts), original, updated: Bytes::from_string(section(pages, 2)), last: file(pages)? })
    }

    fn project(&self) -> Result<Project, TypstBenchError> {
        Ok(Project::new(
            &HashMap::<String, String>::new(),
            Features::default(),
            Arc::clone(&self.fonts),
            Files { overlay: self.original.clone(), ..Files::default() },
            VirtualPath::new("report.typ")?,
            "2026-06-15T12:00:00Z[UTC]".parse()?,
        )?)
    }

    fn prepared(&self, warm: bool) -> Project {
        comemo::evict(0);
        let mut project = must(self.project());
        if warm {
            let prior = must(compile::<PagedDocument>(&project));
            assert_eq!(prior.output.pages().len(), must(usize::try_from(self.pages)), "prior architectural report page count");
        }
        project.files.loader_mut().overlay.insert(self.last, self.updated.clone());
        project.files.reset();
        project
    }

    fn records(&self) -> Vec<(u32, u32)> { (1..=self.pages).map(|page| (page, if page == self.pages { 2 } else { 1 })).collect() }

    fn verify(&self, (project, document): &(Project, PagedDocument)) -> Result<u64, TypstBenchError> {
        fn frame_content(frame: &Frame) -> (usize, usize) {
            frame
                .items()
                .map(|(_, item)| match item {
                    FrameItem::Group(group) => frame_content(&group.frame),
                    FrameItem::Text(_) => (1, 0),
                    FrameItem::Shape(_, _) => (0, 1),
                    FrameItem::Image(_, _, _) | FrameItem::Link(_, _) | FrameItem::Tag(_) => (0, 0),
                })
                .fold((0, 0), |(left_text, left_shapes), (right_text, right_shapes)| (left_text + right_text, left_shapes + right_shapes))
        }
        assert_eq!(document.pages().len(), usize::try_from(self.pages)?, "report page count");
        let selector = selector(project, "<section-record>")?;
        let found = query::<PagedDocument, (u32, u32)>(document, &selector).ok().map_err(TypstBenchError::TypesetList)?;
        let records = found.into_iter().map(|(_, record)| record).collect::<Vec<_>>();
        assert_eq!(records, self.records(), "every section and the edited revision must reach the layout");
        assert!(
            document.pages().iter().all(|page| {
                let (text, shapes) = frame_content(&page.frame);
                text >= 72 && shapes >= 8
            }),
            "each page must retain the 18-row schedule, vector bars and surrounding prose"
        );
        Ok(records_digest(&records))
    }

    fn verify_pdf(&self, files: &[File]) -> Result<u64, TypstBenchError> {
        assert_eq!(files.len(), 1, "one PDF artifact");
        let file = files.first().ok_or(TypstBenchError::MissingPdf)?;
        let parsed = Document::new(file.bytes.as_slice().to_vec(), None)?;
        assert_eq!(parsed.pages().len(), usize::try_from(self.pages)?, "exported report page count");
        let extracted = rasm_pdf::extract(&parsed, 0..parsed.pages().len(), pdf_oxide::PdfDocument::extract_text)?;
        let records = extracted
            .iter()
            .map(|text| -> Result<_, TypstBenchError> {
                let number = |label: &str| -> Result<u32, TypstBenchError> {
                    Ok(text.split_whitespace().tuple_windows().find_map(|(word, amount)| (word == label).then_some(amount)).ok_or(TypstBenchError::MissingLabel)?.parse()?)
                };
                let section = number("Section")?;
                let marks = text
                    .split_whitespace()
                    .filter_map(|word| word.strip_prefix("W-")?.split_once('-'))
                    .map(|(left, right)| Ok((left.parse::<u32>()?, right.parse::<u32>()?)))
                    .collect::<Result<HashSet<_>, TypstBenchError>>()?;
                assert!((1..=18).all(|row| marks.contains(&(section, row))), "PDF must retain every opening schedule row");
                Ok((section, number("Revision")?))
            })
            .collect::<Result<Vec<_>, _>>()?;
        let actual = records_digest(&records);
        assert_digest(records_digest(&self.records()), actual)?;
        Ok(actual)
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum TypstBenchError {
    #[error(transparent)]
    Path(#[from] PathError),
    #[error(transparent)]
    Timestamp(#[from] jiff::Error),
    #[error(transparent)]
    Typeset(#[from] TypesetError),
    #[error("{}", .0.iter().format("\n"))]
    TypesetList(NEVec<TypesetError>),
    #[error(transparent)]
    Pdf(#[from] PdfError),
    #[error(transparent)]
    Bench(#[from] BenchError),
    #[error(transparent)]
    Int(#[from] TryFromIntError),
    #[error(transparent)]
    ParseInt(#[from] ParseIntError),
    #[error("missing exported report PDF")]
    MissingPdf,
    #[error("missing visible record label")]
    MissingLabel,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn benchmarks(profile: &mut Runner<'_>, include_compilation: bool) {
    for pages in [4_u32, 40] {
        let regime = format!("{pages}p");
        let report = OnceCell::new();
        let report = || report.get_or_init(|| must(Report::new(pages)));

        let compilation_cases = include_compilation.then_some([("typst/report-cold", false), ("typst/report-incremental", true)]);
        for (operation, warm) in compilation_cases.into_iter().flatten() {
            profile.case(
                operation,
                &regime,
                u64::from(pages),
                || report().prepared(warm),
                |project| {
                    let result = must(compile::<PagedDocument>(&project));
                    (project, result.output)
                },
                |pair| {
                    let actual = must(report().verify(pair));
                    must(assert_digest(records_digest(&report().records()), actual));
                    actual
                },
            );
        }

        let export = OnceCell::new();
        let export = || {
            export.get_or_init(|| {
                let project = report().prepared(false);
                let output = must(compile::<PagedDocument>(&project)).output;
                (project, output)
            })
        };
        let options = BundleOptions::default();
        let raster = Raster::default();
        let cache = IndexMap::new();
        profile.case(
            "typst/report-pdf",
            &regime,
            u64::from(pages),
            || (),
            |()| {
                let (project, output) = export();
                let generated = must(paged(project, output, PagedFormat::Pdf, &options, &raster, &cache).ok().map_err(TypstBenchError::TypesetList));
                must(generated.files.collect::<Result<Vec<_>, _>>())
            },
            |files| must(report().verify_pdf(files)),
        );
    }
}

fn records_digest(records: &[(u32, u32)]) -> u64 { digest_chunks(records.iter().flat_map(|&record| <[u32; 2]>::from(record).map(u32::to_le_bytes))) }
