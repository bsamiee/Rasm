use core::cell::LazyCell;
use core::iter;
use std::collections::BTreeMap;
use std::sync::Arc;

use color::{OpaqueColor, Srgb};
use image::RgbaImage;
use image_compare::{Algorithm, Similarity};
use itertools::{iproduct, join};
use jiff::Timestamp;
use krilla::configure::Archival;
use krilla::metadata::Metadata;
use kurbo::{Affine, Point, Rect, Shape as _, Vec2};
use linebender_resource_handle::{Blob, FontData};
use linesweeper::FillRule;
use lopdf::{Dictionary, Object, Stream, dictionary};
use nonempty_collections::{NEVec, nev};
use pdf_oxide::PdfDocument;
use pdf_oxide::compliance::{ConversionConfig, ConversionResult, PdfALevel};
use pdf_oxide::editor::SaveOptions;
use pdf_oxide::layout::TextSpan;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_drawing::pages::{Layer, Page};
use rasm_drawing::{Color, Element, Glyph, GlyphRun, Path, Pen, Placement, PositiveLength, Region, Resolution, Target};
use rasm_pdf::{
    Document, Options, Part, Paths, PdfError, Raster, Standard, Standards, Verdict, assemble, author, compare, convert, extract, fields, overlay, paths, render, save, set_fields, validate,
};
use skrifa::instance::LocationRef;
use skrifa::{FontRef, MetadataProvider as _};
use strum::{IntoStaticStr, VariantArray};
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::f64::{Length, LinearNumberDensity};
use uom::si::length::point_computer;
use uom::si::linear_number_density::per_inch;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Drawing {
    Linework,
    Glyphs,
}

impl Drawing {
    const fn probes(self) -> &'static [Probe] {
        match self {
            Self::Linework => &LINEWORK,
            Self::Glyphs => &LETTERED,
        }
    }

    fn pages(self, count: u32, revision: u32) -> NEVec<Page> {
        let face: LazyCell<Face> = LazyCell::new(Face::embedded);
        must(NEVec::try_from_vec((0..count).map(|sheet| self.page(&face, sheet, revision)).collect()).ok_or("survey holds a page"))
    }

    fn page(self, face: &LazyCell<Face>, sheet: u32, revision: u32) -> Page {
        let marks = match self {
            Self::Linework => (0..CELLS).flat_map(|cell| cell_marks(sheet, cell)).collect::<Vec<_>>(),
            Self::Glyphs => (0..LINES).map(|row| Element::Glyphs { run: face.run(&line(sheet, row), Point::new(48.0, f64::from(132 + 11 * row))), color: BLACK, .. }).collect(),
        };
        let frame = [filled(Rect::new(36.0, 708.0, 576.0, 756.0)), filled(Rect::from_origin_size((f64::from(48 + 48 * revision), 96.0), (24.0, 12.0)))];
        sheet_page(iter::chain(frame, marks).collect())
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Proof {
    Vector,
    Glyphs,
}

impl Proof {
    const fn drawing(self) -> Drawing {
        match self {
            Self::Vector => Drawing::Linework,
            Self::Glyphs => Drawing::Glyphs,
        }
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Change {
    Equal,
    Shifted,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Edit {
    Assemble,
    Overlay,
    SetFields,
    Save,
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Archive {
    Validate,
    Convert,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const PAGES: [u32; 2] = [10, 1_000];
const DPI: [u32; 2] = [36, 360];
const RECTANGLES: [u32; 2] = [1_000, 100_000];
const SHEET: [u32; 2] = [612, 792];
const CELLS: u32 = 96;
const LINES: u32 = 48;
const ROWS: usize = 48;
const PER_PAGE: u32 = 1_000;
const PROOF_PAGES: u32 = 2;
const PROBE_DPI: u32 = 72;
const POINTS: f32 = 9.0;
const SEED: u64 = 7;
const APPLICATION: &str = "specification";
const FAMILY: &str = "Libertinus Serif";
const CREATED: &str = "2026-06-15T12:00:00Z[UTC]";
const STAMP: &str = "2026-06-15T12:00:00Z";
const STANDARD: Standard = Standard::Archival(PdfALevel::A2b);
const TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 0.05);
const BLACK: Color = Color::Srgb(OpaqueColor::new([0.0; 3]));
const BLUE: OpaqueColor<Srgb> = OpaqueColor::new([0.0, 0.0, 1.0]);
const REVISIONS: [OpaqueColor<Srgb>; 2] = [OpaqueColor::new([1.0, 0.0, 0.0]), BLUE];
const TITLE: Probe = Probe { x: 306, y: 732, color: [0; 3], fact: "title band fills black" };
const MARGIN: Probe = Probe { x: 18, y: 18, color: [u8::MAX; 3], fact: "margin stays white" };
const MARKER: Probe = Probe { x: 60, y: 102, color: [0; 3], fact: "revision marker fills black" };
const CELL: Probe = Probe { x: 66, y: 146, color: [0; 3], fact: "survey cell fills black" };
const GAP: Probe = Probe { x: 102, y: 146, color: [u8::MAX; 3], fact: "gap between cells stays white" };
const LINEWORK: [Probe; 5] = [TITLE, MARGIN, MARKER, CELL, GAP];
const LETTERED: [Probe; 3] = [TITLE, MARGIN, MARKER];
const OVERLAID: [Probe; 5] = [
    TITLE,
    MARGIN,
    CELL,
    Probe { x: 60, y: 102, color: [u8::MAX, 0, 0], fact: "earlier-only marker takes the first revision color" },
    Probe { x: 108, y: 102, color: [0, 0, u8::MAX], fact: "later-only marker takes the second revision color" },
];

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Clone, Copy)]
struct Probe {
    x: u32,
    y: u32,
    color: [u8; 3],
    fact: &'static str,
}

impl Probe {
    fn sampled(self, dpi: u32, image: &RgbaImage) -> Result<[u8; 3], Refused> {
        let [red, green, blue, alpha] = image.get_pixel_checked(self.x * dpi / 72, self.y * dpi / 72).or_refuse("probe lies inside the raster")?.0;
        Refused::unless(alpha == u8::MAX && iter::zip([red, green, blue], self.color).all(|(channel, wanted)| channel.abs_diff(wanted) < 48), self.fact).map(|()| self.color)
    }
}

struct Face {
    blob: Blob<u8>,
    index: u32,
    family: Arc<str>,
}

impl Face {
    fn embedded() -> Self {
        let (font, info) = must(typst_kit::fonts::embedded().find(|(_, info)| info.family == FAMILY).ok_or("embedded fonts hold the survey family"));
        Self { blob: Blob::from(font.data().as_slice().to_vec()), index: font.index(), family: Arc::from(info.family.as_str()) }
    }

    fn run(&self, text: &str, origin: Point) -> GlyphRun {
        let font = must(FontRef::from_index(self.blob.data(), self.index));
        let charmap = font.charmap();
        let metrics = font.glyph_metrics(skrifa::instance::Size::new(POINTS), LocationRef::default());
        let glyphs = text
            .char_indices()
            .map(|(start, character)| {
                let id = must(charmap.map(character).ok_or("survey face maps every character"));
                let advance = must(metrics.advance_width(id).ok_or("survey face advances every glyph"));
                Glyph { id: id.to_u32(), cluster: (start..start + character.len_utf8()).into(), advance: Vec2::new(f64::from(advance), 0.0), offset: Vec2::ZERO }
            })
            .collect();
        GlyphRun {
            font: FontData::new(self.blob.clone(), self.index),
            family: Arc::clone(&self.family),
            size: must(StrictlyPositiveFinite::new(f64::from(POINTS))),
            variations: Arc::from([]),
            glyphs,
            text: Arc::from(text),
            placement: must(Placement::try_new(Affine::translate(origin.to_vec2()))),
            target: Target::Model,
        }
    }
}

struct Survey {
    pages: NEVec<Page>,
    options: Options,
    drawing: Drawing,
}

impl Survey {
    fn new(drawing: Drawing, pages: u32) -> Self { Self { pages: drawing.pages(pages, 0), options: options(None), drawing } }

    fn authored(&self) -> Result<Document, PdfError> { author(&self.pages, &self.options) }

    fn drawn(&self, authored: &Result<Document, PdfError>) -> Result<u64, Refused> {
        let document = authored.as_ref().or_refuse("pdf author")?;
        let pages = self.pages.len().get();
        Refused::equal(document.pages().len(), pages, "authored page count")?;
        match self.drawing {
            Drawing::Linework => Ok(()),
            Drawing::Glyphs => Refused::unless(
                extract(document, [0], PdfDocument::extract_text).or_refuse("authored text")?.first().is_some_and(|text| text.contains(&line(0, 0))),
                "glyph runs extract to their text",
            ),
        }?;
        let colors = [0, pages - 1].into_iter().map(|page| probed(document, page, self.drawing.probes())).try_collect::<Vec<_>>()?;
        Ok(digest(colors.into_iter().flatten()))
    }
}

struct Proofs {
    document: Document,
    raster: Raster,
    dpi: u32,
    drawing: Drawing,
}

impl Proofs {
    fn new(proof: Proof, dpi: u32) -> Self {
        let drawing = proof.drawing();
        Self { document: must(author(drawing.pages(PROOF_PAGES, 0), &options(None))), raster: raster(dpi), dpi, drawing }
    }

    fn rendered(&self) -> Result<Vec<RgbaImage>, PdfError> { (0..self.document.pages().len()).map(|page| render(&self.document, page, &self.raster)).try_collect() }

    fn proofed(&self, rendered: &Result<Vec<RgbaImage>, PdfError>) -> Result<u64, Refused> {
        let images = rendered.as_ref().or_refuse("pdf render")?;
        Refused::equal(images.len(), self.document.pages().len(), "rendered page count")?;
        let size = SHEET.map(|side| (side * self.dpi).div_ceil(72));
        let colors = images
            .iter()
            .map(|image| {
                Refused::unless(<[u32; 2]>::from(image.dimensions()) == size, "raster size follows the resolution")?;
                self.drawing.probes().iter().map(|probe| probe.sampled(self.dpi, image)).try_collect::<Vec<_>>()
            })
            .try_collect::<Vec<_>>()?;
        Ok(digest(colors.into_iter().flatten()))
    }
}

struct Pair {
    earlier: Document,
    later: Document,
    raster: Raster,
    change: Change,
}

impl Pair {
    fn new(change: Change, dpi: u32) -> Self {
        let earlier = must(author(Drawing::Linework.pages(1, 0), &options(None)));
        let later = match change {
            Change::Equal => earlier.clone(),
            Change::Shifted => must(author(Drawing::Linework.pages(1, 1), &options(None))),
        };
        Self { earlier, later, raster: raster(dpi), change }
    }

    fn compared(&self) -> Result<Similarity, PdfError> { compare([(&self.earlier, 0), (&self.later, 0)], &self.raster, &Algorithm::MSSIMSimple) }

    fn scored(&self, compared: &Result<Similarity, PdfError>) -> Result<u64, Refused> {
        let score = compared.as_ref().or_refuse("pdf compare")?.score;
        match self.change {
            Change::Equal => Refused::near(score, 1.0, 1.0e-9, "equal pages score SSIM 1"),
            Change::Shifted => Refused::unless(score < 1.0, "a shifted marker lowers SSIM below 1"),
        }?;
        Ok(digest([score.to_bits().to_le_bytes()]))
    }
}

struct Plan {
    pages: usize,
    document: Document,
    count: usize,
    area: f64,
}

impl Plan {
    fn new(count: u32) -> Self {
        let mut generator = ChaCha8Rng::seed_from_u64(SEED);
        let rectangles = (0..count)
            .map(|index| {
                let origin = (f64::from(24 + 22 * (index % 25)), f64::from(24 + 18 * (index / 25 % 40)));
                Rect::from_origin_size(origin, (f64::from(generator.random_range(4_u32..20)), f64::from(generator.random_range(4_u32..16))))
            })
            .collect::<Vec<_>>();
        let sheets = rectangles.chunks(must(usize::try_from(PER_PAGE))).map(|chunk| sheet_page(chunk.iter().copied().map(filled).collect()));
        let pages = must(NEVec::try_from_vec(sheets.collect()).ok_or("plan holds a page"));
        Self { pages: pages.len().get(), document: must(author(pages, &options(None))), count: rectangles.len(), area: rectangles.iter().map(Rect::area).sum() }
    }

    fn traced(&self) -> Result<Vec<Paths>, PdfError> { paths(&self.document, 0..self.pages, None, TOLERANCE) }

    fn rectangles(&self, traced: &Result<Vec<Paths>, PdfError>) -> Result<u64, Refused> {
        let rectangles = traced
            .as_ref()
            .or_refuse("pdf paths")?
            .iter()
            .flat_map(|page| page.elements.iter().chain(page.layers.iter().flat_map(|layer| &layer.elements)))
            .filter_map(|element| match element {
                Element::Fill { region, .. } => region.as_rect(),
                _ => None,
            })
            .collect::<Vec<_>>();
        Refused::equal(rectangles.len(), self.count, "every authored rectangle traces as one rectangle")?;
        let area = rectangles.iter().map(Rect::area).sum::<f64>();
        Refused::near(area, self.area, 1.0e-6 * self.area, "traced rectangle areas sum to the authored total")?;
        Ok(digest([rectangles.len().to_le_bytes(), area.to_bits().to_le_bytes()]))
    }
}

struct Specification {
    document: Document,
    pages: usize,
    expected: u64,
}

impl Specification {
    fn new(pages: u32) -> Self {
        let (document, text) = specification(pages);
        Self { document, pages: text.len(), expected: digest(text.iter().map(String::as_bytes)) }
    }

    fn spans(&self) -> Result<Vec<Vec<TextSpan>>, PdfError> { extract(&self.document, 0..self.pages, PdfDocument::extract_spans) }

    fn read(&self, spans: &Result<Vec<Vec<TextSpan>>, PdfError>) -> Result<u64, Refused> {
        let actual = lines(spans.as_ref().or_refuse("pdf extract")?)?;
        Refused::equal(actual, self.expected, "extracted text equals the content streams").map(|()| actual)
    }
}

struct Assembly {
    parts: NEVec<Part>,
    pages: usize,
    expected: u64,
}

impl Assembly {
    fn new(pages: u32) -> Self {
        let (document, text) = specification(pages);
        let reversed = must(NEVec::try_from_vec((0..text.len()).rev().collect()).ok_or("assembly selects a page"));
        Self { parts: nev![Part { document, pages: Some(reversed) }], pages: text.len(), expected: digest(text.iter().rev().map(String::as_bytes)) }
    }

    fn assembled(&self) -> Result<Document, PdfError> { assemble(&self.parts, APPLICATION) }

    fn ordered(&self, assembled: &Result<Document, PdfError>) -> Result<u64, Refused> {
        let document = assembled.as_ref().or_refuse("pdf assemble")?;
        Refused::equal(document.pages().len(), self.pages, "assembled page count")?;
        let actual = lines(&extract(document, 0..self.pages, PdfDocument::extract_spans).or_refuse("assembled text")?)?;
        Refused::equal(actual, self.expected, "assembled pages follow the reversed selection").map(|()| actual)
    }
}

struct Revisions {
    pages: usize,
    earlier: Document,
    later: Document,
}

impl Revisions {
    fn new(pages: u32) -> Self {
        let [earlier, later] = [0, 1].map(|revision| must(author(Drawing::Linework.pages(pages, revision), &options(None))));
        Self { pages: earlier.pages().len(), earlier, later }
    }

    fn overlaid(&self) -> Result<Document, PdfError> { overlay(&self.earlier, &self.later, (0..self.pages).map(|page| (page, page)), REVISIONS) }

    fn colored(&self, overlaid: &Result<Document, PdfError>) -> Result<u64, Refused> {
        let document = overlaid.as_ref().or_refuse("pdf overlay")?;
        Refused::equal(document.pages().len(), self.pages, "overlay sheet count")?;
        let colors = [0, self.pages - 1].into_iter().map(|page| probed(document, page, &OVERLAID)).try_collect::<Vec<_>>()?;
        Ok(digest(colors.into_iter().flatten()))
    }
}

struct Fielding {
    document: Document,
    edits: Vec<(usize, BTreeMap<Arc<str>, Arc<str>>)>,
    stamp: Timestamp,
}

impl Fielding {
    fn new(pages: u32) -> Self {
        let (document, text) = specification(pages);
        let edits = (0..text.len()).map(|page| (page, BTreeMap::from([(Arc::from("sheet"), Arc::from(format!("A-{page:03}"))), (Arc::from("status"), Arc::from("issued"))]))).collect();
        Self { document, edits, stamp: must(STAMP.parse()) }
    }

    fn fielded(&self) -> Result<Document, PdfError> { set_fields(&self.document, APPLICATION, self.edits.iter().map(|(page, entry)| (*page, entry)), self.stamp) }

    fn persisted(&self, fielded: &Result<Document, PdfError>) -> Result<u64, Refused> {
        let revised = fielded.as_ref().or_refuse("pdf set_fields")?;
        let original = self.document.data().as_ref();
        let appended = revised.data().as_ref();
        Refused::unless(appended.len() > original.len() && appended.starts_with(original), "fields append an incremental update")?;
        let persisted = fields(revised, APPLICATION).or_refuse("persisted fields")?;
        Refused::unless(persisted.iter().eq(self.edits.iter().map(|(_, entry)| entry)), "every page edit persists")?;
        Ok(digest(persisted.iter().flat_map(|entry| entry.iter().flat_map(|(key, value)| [key.as_bytes(), value.as_bytes()]))))
    }
}

struct Saving {
    document: Document,
    pages: usize,
    edits: Vec<BTreeMap<Arc<str>, Arc<str>>>,
}

impl Saving {
    fn new(pages: u32) -> Self {
        let Fielding { document, edits, stamp } = Fielding::new(pages);
        Self {
            document: must(set_fields(&document, APPLICATION, edits.iter().map(|(page, entry)| (*page, entry)), stamp)),
            pages: edits.len(),
            edits: edits.into_iter().map(|(_, entry)| entry).collect(),
        }
    }

    fn saved(&self, mut generator: ChaCha8Rng) -> Result<Vec<u8>, PdfError> { save(&self.document, SaveOptions::full_rewrite(), &mut generator) }

    fn reachable(&self, saved: &Result<Vec<u8>, PdfError>) -> Result<u64, Refused> {
        let bytes = saved.as_ref().or_refuse("pdf save")?;
        let reopened = Document::new(bytes.clone(), None).or_refuse("saved document reopens")?;
        Refused::equal(reopened.pages().len(), self.pages, "saved page count")?;
        Refused::unless(fields(&reopened, APPLICATION).or_refuse("saved fields")? == self.edits, "saved fields persist")?;
        let mut structure = lopdf::Document::load_mem(bytes).or_refuse("saved structure")?;
        Refused::unless(structure.prune_objects().is_empty(), "saved document holds reachable objects alone")?;
        Ok(digest([structure.objects.len().to_le_bytes()]))
    }
}

struct Archived {
    pages: usize,
    document: Document,
}

impl Archived {
    fn new(archive: Archive, pages: u32) -> Self {
        let archival = match archive {
            Archive::Validate => Some(Archival::A2_B),
            Archive::Convert => None,
        };
        let document = must(author(Drawing::Linework.pages(pages, 0), &options(archival)));
        Self { pages: document.pages().len(), document }
    }

    fn validated(&self) -> Result<Vec<Verdict>, PdfError> { validate(&self.document, [STANDARD]) }

    fn converted(&self) -> Result<(Document, ConversionResult), PdfError> { convert(&self.document, PdfALevel::A2b, ConversionConfig::default()) }

    fn archived(&self, converted: &Result<(Document, ConversionResult), PdfError>) -> Result<u64, Refused> {
        let (document, _) = converted.as_ref().or_refuse("pdf convert")?;
        Refused::equal(document.pages().len(), self.pages, "converted page count")?;
        validate(document, [STANDARD]).as_deref().or_refuse("converted validation").and_then(conformant)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn options(archival: Option<Archival>) -> Options {
    Options {
        application: Arc::from(APPLICATION),
        metadata: Metadata::new().title("Facade survey".to_owned()),
        created: must(CREATED.parse()),
        standards: Standards { archival, .. },
        fonts: Arc::new(fontdb::Database::new()),
        tolerance: TOLERANCE,
        ..
    }
}

fn raster(dpi: u32) -> Raster { Raster { resolution: must(Resolution::try_new(LinearNumberDensity::new::<per_inch>(f64::from(dpi)))), .. } }

fn sheet_page(elements: Vec<Element>) -> Page {
    Page {
        size: kurbo::Size::new(f64::from(SHEET[0]), f64::from(SHEET[1])),
        unit: must(PositiveLength::try_new(Length::new::<point_computer>(1.0))),
        layers: vec![Layer { name: Arc::from("Survey"), elements, .. }],
        ..
    }
}

fn filled(rectangle: Rect) -> Element { Element::Fill { region: must(Region::new(rectangle, FillRule::NonZero, TOLERANCE)), color: BLACK, .. } }

fn cell_marks(sheet: u32, cell: u32) -> [Element; 2] {
    let area = Rect::from_origin_size((f64::from(48 + 66 * (cell % 8)), f64::from(132 + 46 * (cell / 8))), (f64::from(40 + sheet % 5), 28.0));
    let outline = Element::Stroke { path: must(Path::try_new(area.inflate(3.0, 3.0).to_path(0.1))), pen: Pen { width: as_const!(PositiveFinite, 1.0), color: Color::Srgb(BLUE), .. }, linetype: None };
    [filled(area), outline]
}

fn line(sheet: u32, row: u32) -> String { format!("P{sheet:03}-R{row:02} Section {} masonry tolerance {} mm", row + 1, 5 + row % 7) }

fn probed(document: &Document, page: usize, probes: &[Probe]) -> Result<Vec<[u8; 3]>, Refused> {
    let image = render(document, page, &raster(PROBE_DPI)).or_refuse("probe render")?;
    probes.iter().map(|probe| probe.sampled(PROBE_DPI, &image)).try_collect()
}

fn specification(pages: u32) -> (Document, Vec<String>) {
    let text = (0..pages).map(|page| join((0..ROWS).map(|row| format!("P{page:03}-R{row:02} Section {} masonry concrete tolerance {} mm", row + 1, 5 + row % 7)), "\n")).collect::<Vec<_>>();
    let mut structure = lopdf::Document::with_version("1.7");
    let parent = must(structure.try_new_object_id());
    let font = must(structure.try_add_object(dictionary! { "Type" => "Font", "Subtype" => "Type1", "BaseFont" => "Courier" }));
    let kids = text
        .iter()
        .map(|page| {
            let operators =
                itertools::Itertools::format_with(page.lines().zip(0..ROWS), "", |(row_text, row), line| line(&format_args!("BT /F1 10 Tf 36 {} Td ({row_text}) Tj ET\n", 750 - row * 14))).to_string();
            let mut content = Stream::new(Dictionary::new(), operators.into_bytes());
            must(content.compress());
            let contents = must(structure.try_add_object(content));
            Object::Reference(must(structure.try_add_object(dictionary! {
                "Type" => "Page",
                "Parent" => parent,
                "MediaBox" => [0, 0, SHEET[0], SHEET[1]].map(|edge| Object::from(i64::from(edge))).to_vec(),
                "Resources" => dictionary! { "Font" => dictionary! { "F1" => font } },
                "Contents" => contents,
            })))
        })
        .collect::<Vec<_>>();
    structure.set_object(parent, dictionary! { "Type" => "Pages", "Count" => must(i64::try_from(kids.len())), "Kids" => kids });
    let root = must(structure.try_add_object(dictionary! { "Type" => "Catalog", "Pages" => parent }));
    structure.trailer.set("Root", root);
    let mut bytes = Vec::new();
    must(structure.save_to(&mut bytes));
    (must(Document::new(bytes, None)), text)
}

fn lines(spans: &[Vec<TextSpan>]) -> Result<u64, Refused> {
    let pages = spans
        .iter()
        .map(|page| {
            Refused::equal(page.len(), ROWS, "each content-stream row extracts as one span")?;
            Refused::unless(
                page.iter().all(|span| {
                    let bounds = span.bbox;
                    (bounds.x - 36.0).abs() <= 3.0 && bounds.width > 0.0 && bounds.height > 0.0 && bounds.y >= 0.0 && bounds.x + bounds.width <= 612.0 && bounds.y + bounds.height <= 792.0
                }),
                "spans keep the left margin inside the page",
            )?;
            Refused::unless(page.array_windows().all(|[upper, lower]| (12.0..=16.0).contains(&(upper.bbox.y - lower.bbox.y).abs())), "spans keep the 14-point row pitch")
                .map(|()| join(page.iter().map(|span| span.text.as_str()), "\n"))
        })
        .try_collect::<Vec<_>>()?;
    Ok(digest(pages))
}

fn conformant(verdicts: &[Verdict]) -> Result<u64, Refused> {
    match verdicts {
        [Verdict::Archival(result)] => Refused::unless(result.level == PdfALevel::A2b && result.is_compliant && result.errors.is_empty(), "PDF/A-2b validator passes")
            .map(|()| digest([format!("{}{}", result.level.xmp_part(), result.level.conformance())])),
        _ => Err(Refused::from("validator returns one archival verdict")),
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let pages = |count: u32| (Size::new(u64::from(count), "pages"), Throughput::Elements(u64::from(count)));
    let pixels = |dpi: u32| Throughput::Elements(SHEET.map(|side| u64::from((side * dpi).div_ceil(72))).iter().product());
    iproduct!(Drawing::VARIANTS, PAGES)
        .map(move |(&drawing, count)| {
            let (size, throughput) = pages(count);
            Case::new(Id::new("pdf-author", drawing.into(), size), throughput, move || Survey::new(drawing, count), Survey::authored, Survey::drawn).pooled()
        })
        .chain(iproduct!(Proof::VARIANTS, DPI).map(move |(&proof, dpi)| {
            Case::new(Id::new("pdf-render", proof.into(), Size::new(u64::from(dpi), "dpi")), pixels(dpi), move || Proofs::new(proof, dpi), Proofs::rendered, Proofs::proofed).concurrent()
        }))
        .chain(iproduct!(Change::VARIANTS, DPI).map(move |(&change, dpi)| {
            Case::new(Id::new("pdf-compare", change.into(), Size::new(u64::from(dpi), "dpi")), pixels(dpi), move || Pair::new(change, dpi), Pair::compared, Pair::scored).pooled()
        }))
        .chain(RECTANGLES.into_iter().map(|count| {
            Case::new(Id::new("pdf-paths", "rectangles", Size::new(u64::from(count), "paths")), Throughput::Elements(u64::from(count)), move || Plan::new(count), Plan::traced, Plan::rectangles)
                .pooled()
        }))
        .chain(PAGES.into_iter().map(move |count| {
            let (size, throughput) = pages(count);
            Case::new(Id::new("pdf-text", "spans", size), throughput, move || Specification::new(count), Specification::spans, Specification::read).concurrent()
        }))
        .chain(iproduct!(Edit::VARIANTS, PAGES).map(move |(&edit, count)| {
            let (size, throughput) = pages(count);
            let id = Id::new("pdf-edit", edit.into(), size);
            match edit {
                Edit::Assemble => Case::new(id, throughput, move || Assembly::new(count), Assembly::assembled, Assembly::ordered).pooled(),
                Edit::Overlay => Case::new(id, throughput, move || Revisions::new(count), Revisions::overlaid, Revisions::colored).pooled(),
                Edit::SetFields => Case::new(id, throughput, move || Fielding::new(count), Fielding::fielded, Fielding::persisted).pooled(),
                Edit::Save => Case::per_call(id, throughput, move || Saving::new(count), |_| ChaCha8Rng::seed_from_u64(SEED), Saving::saved, Saving::reachable),
            }
        }))
        .chain(iproduct!(Archive::VARIANTS, PAGES).map(move |(&archive, count)| {
            let (size, throughput) = pages(count);
            let id = Id::new("pdf-archive", archive.into(), size);
            match archive {
                Archive::Validate =>
                    Case::new(id, throughput, move || Archived::new(archive, count), Archived::validated, |_, validated| validated.as_deref().or_refuse("pdf validate").and_then(conformant))
                        .concurrent(),
                Archive::Convert => Case::new(id, throughput, move || Archived::new(archive, count), Archived::converted, Archived::archived).concurrent(),
            }
        }))
}
