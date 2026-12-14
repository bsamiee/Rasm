use core::cell::LazyCell;
use core::iter;
use std::collections::BTreeMap;
use std::sync::Arc;

use color::{OpaqueColor, Srgb};
use image::RgbaImage;
use image_compare::Algorithm;
use itertools::{Either, iproduct, join};
use jiff::Timestamp;
use krilla::configure::Archival;
use krilla::metadata::Metadata;
use kurbo::{Affine, Rect, Shape as _, Vec2};
use linebender_resource_handle::{Blob, FontData};
use linesweeper::FillRule;
use lopdf::{Dictionary, Object, Stream, dictionary};
use nonempty_collections::{NEVec, nev};
use pdf_oxide::PdfDocument;
use pdf_oxide::compliance::{ConversionConfig, PdfALevel};
use pdf_oxide::editor::SaveOptions;
use pdf_oxide::layout::TextSpan;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_drawing::pages::{Layer, Page};
use rasm_drawing::{Color, Element, Glyph, GlyphRun, Path, Pen, Placement, PositiveLength, Region, Resolution, Target};
use rasm_pdf::{Document, Options, Part, Raster, Standard, Standards, Verdict, assemble, author, compare, convert, extract, fields, overlay, paths, render, save, set_fields, validate};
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
            Self::Linework => &[TITLE, MARGIN, MARKER, CELL, Probe { x: 102, y: 146, color: [u8::MAX; 3], fact: "gap between cells stays white" }],
            Self::Glyphs => &[TITLE, MARGIN, MARKER],
        }
    }

    fn pages(self, count: u32, revision: u32) -> NEVec<Page> {
        let face = LazyCell::new(|| {
            let (font, info) = must(typst_kit::fonts::embedded().find(|(_, info)| info.family == "Libertinus Serif").ok_or("embedded fonts hold the survey family"));
            (Blob::from(font.data().as_slice().to_vec()), font.index(), Arc::<str>::from(info.family.as_str()))
        });
        let pages = (0..count)
            .map(|sheet| {
                let marks = match self {
                    Self::Linework => Either::Left((0..96_u32).flat_map(|cell| {
                        let area = Rect::from_origin_size((f64::from(48 + 66 * (cell % 8)), f64::from(132 + 46 * (cell / 8))), (f64::from(40 + sheet % 5), 28.0));
                        [
                            filled(area),
                            Element::Stroke {
                                path: must(Path::try_new(area.inflate(3.0, 3.0).to_path(0.1))),
                                pen: Pen { width: as_const!(PositiveFinite, 1.0), color: Color::Srgb(BLUE), .. },
                                linetype: None,
                            },
                        ]
                    })),
                    Self::Glyphs => {
                        let (blob, index, family) = &*face;
                        let font = must(FontRef::from_index(blob.data(), *index));
                        Either::Right((0..48).map(move |row| {
                            let charmap = font.charmap();
                            let metrics = font.glyph_metrics(skrifa::instance::Size::new(POINTS), LocationRef::default());
                            let text = line(sheet, row);
                            let glyphs = text
                                .char_indices()
                                .map(|(start, character)| {
                                    let id = must(charmap.map(character).ok_or("survey face maps every character"));
                                    let advance = must(metrics.advance_width(id).ok_or("survey face advances every glyph"));
                                    Glyph { id: id.to_u32(), cluster: (start..start + character.len_utf8()).into(), advance: Vec2::new(f64::from(advance), 0.0), offset: Vec2::ZERO }
                                })
                                .collect();
                            Element::Glyphs {
                                run: GlyphRun {
                                    font: FontData::new(blob.clone(), *index),
                                    family: Arc::clone(family),
                                    size: must(StrictlyPositiveFinite::new(f64::from(POINTS))),
                                    variations: Arc::from([]),
                                    glyphs,
                                    text: Arc::from(text),
                                    placement: must(Placement::try_new(Affine::translate(Vec2::new(48.0, f64::from(132 + 11 * row))))),
                                    target: Target::Model,
                                },
                                color: BLACK,
                                ..
                            }
                        }))
                    }
                };
                let frame = [filled(Rect::new(36.0, 708.0, 576.0, 756.0)), filled(Rect::from_origin_size((f64::from(48 + 48 * revision), 96.0), (24.0, 12.0)))];
                sheet_page(iter::chain(frame, marks).collect())
            })
            .collect();
        must(NEVec::try_from_vec(pages).ok_or("survey holds a page"))
    }
}

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Proof {
    Vector,
    Glyphs,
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
const SHEET: [u32; 2] = [612, 792];
const ROWS: usize = 48;
const PROBE_DPI: u32 = 72;
const POINTS: f32 = 9.0;
const SEED: u64 = 7;
const APPLICATION: &str = "specification";
const STANDARD: Standard = Standard::Archival(PdfALevel::A2b);
const TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 0.05);
const BLACK: Color = Color::Srgb(OpaqueColor::new([0.0; 3]));
const BLUE: OpaqueColor<Srgb> = OpaqueColor::new([0.0, 0.0, 1.0]);
const TITLE: Probe = Probe { x: 306, y: 732, color: [0; 3], fact: "title band fills black" };
const MARGIN: Probe = Probe { x: 18, y: 18, color: [u8::MAX; 3], fact: "margin stays white" };
const MARKER: Probe = Probe { x: 60, y: 102, color: [0; 3], fact: "revision marker fills black" };
const CELL: Probe = Probe { x: 66, y: 146, color: [0; 3], fact: "survey cell fills black" };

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

struct Survey {
    pages: NEVec<Page>,
    options: Options,
    drawing: Drawing,
}

struct Proofs {
    document: Document,
    raster: Raster,
    dpi: u32,
    drawing: Drawing,
}

struct Pair {
    earlier: Document,
    later: Document,
    raster: Raster,
    change: Change,
}

struct Plan {
    pages: usize,
    document: Document,
    count: usize,
    area: f64,
}

struct Specification {
    document: Document,
    pages: usize,
    expected: u64,
}

struct Assembly {
    parts: NEVec<Part>,
    pages: usize,
    expected: u64,
}

struct Revisions {
    pages: usize,
    earlier: Document,
    later: Document,
}

struct Fielding {
    document: Document,
    edits: Vec<(usize, BTreeMap<Arc<str>, Arc<str>>)>,
    stamp: Timestamp,
}

impl Fielding {
    fn new(pages: u32) -> Self {
        let (document, text) = specification(pages);
        let edits = Vec::from_fn(text.len(), |page| (page, BTreeMap::from([(Arc::from("sheet"), Arc::from(format!("A-{page:03}"))), (Arc::from("status"), Arc::from("issued"))])));
        Self { document, edits, stamp: must("2026-06-15T12:00:00Z".parse()) }
    }
}

struct Saving {
    document: Document,
    pages: usize,
    edits: Vec<BTreeMap<Arc<str>, Arc<str>>>,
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn options(archival: Option<Archival>) -> Options {
    Options {
        application: Arc::from(APPLICATION),
        metadata: Metadata::new().title("Facade survey".to_owned()),
        created: must("2026-06-15T12:00:00Z[UTC]".parse()),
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
    let page_extent = |count: u32| (Size::new(u64::from(count), "pages"), Throughput::Elements(u64::from(count)));
    let pixels = |dpi: u32| Throughput::Elements(SHEET.map(|side| u64::from((side * dpi).div_ceil(72))).iter().product());
    iproduct!(Drawing::VARIANTS, PAGES)
        .map(move |(&drawing, count)| {
            let (size, throughput) = page_extent(count);
            Case::new(
                Id::new("pdf-author", drawing.into(), size),
                throughput,
                move || Survey { pages: drawing.pages(count, 0), options: options(None), drawing },
                |survey| author(&survey.pages, &survey.options),
                |survey, authored| {
                    let document = authored.as_ref().or_refuse("pdf author")?;
                    let pages = survey.pages.len().get();
                    Refused::equal(document.pages().len(), pages, "authored page count")?;
                    match survey.drawing {
                        Drawing::Linework => Ok(()),
                        Drawing::Glyphs => Refused::unless(
                            extract(document, [0], PdfDocument::extract_text).or_refuse("authored text")?.first().is_some_and(|text| text.contains(&line(0, 0))),
                            "glyph runs extract to their text",
                        ),
                    }?;
                    let colors = [0, pages - 1].into_iter().map(|page| probed(document, page, survey.drawing.probes())).collect::<Result<Vec<_>, _>>()?;
                    Ok(digest(colors.into_iter().flatten()))
                },
            )
            .pooled()
        })
        .chain(iproduct!(Proof::VARIANTS, DPI).map(move |(&proof, dpi)| {
            Case::new(
                Id::new("pdf-render", proof.into(), Size::new(u64::from(dpi), "dpi")),
                pixels(dpi),
                move || {
                    let drawing = match proof {
                        Proof::Vector => Drawing::Linework,
                        Proof::Glyphs => Drawing::Glyphs,
                    };
                    Proofs { document: must(author(drawing.pages(2, 0), &options(None))), raster: raster(dpi), dpi, drawing }
                },
                |proofs| (0..proofs.document.pages().len()).map(|page| render(&proofs.document, page, &proofs.raster)).collect::<Result<Vec<_>, _>>(),
                |proofs, rendered| {
                    let images = rendered.as_ref().or_refuse("pdf render")?;
                    Refused::equal(images.len(), proofs.document.pages().len(), "rendered page count")?;
                    let size = SHEET.map(|side| (side * proofs.dpi).div_ceil(72));
                    let colors = images
                        .iter()
                        .map(|image| {
                            Refused::unless(<[u32; 2]>::from(image.dimensions()) == size, "raster size follows the resolution")?;
                            proofs.drawing.probes().iter().map(|probe| probe.sampled(proofs.dpi, image)).collect::<Result<Vec<_>, _>>()
                        })
                        .collect::<Result<Vec<_>, _>>()?;
                    Ok(digest(colors.into_iter().flatten()))
                },
            )
            .concurrent()
        }))
        .chain(iproduct!(Change::VARIANTS, DPI).map(move |(&change, dpi)| {
            Case::new(
                Id::new("pdf-compare", change.into(), Size::new(u64::from(dpi), "dpi")),
                pixels(dpi),
                move || {
                    let earlier = must(author(Drawing::Linework.pages(1, 0), &options(None)));
                    let later = match change {
                        Change::Equal => earlier.clone(),
                        Change::Shifted => must(author(Drawing::Linework.pages(1, 1), &options(None))),
                    };
                    Pair { earlier, later, raster: raster(dpi), change }
                },
                |pair| compare([(&pair.earlier, 0), (&pair.later, 0)], &pair.raster, &Algorithm::MSSIMSimple),
                |pair, compared| {
                    let score = compared.as_ref().or_refuse("pdf compare")?.score;
                    match pair.change {
                        Change::Equal => Refused::near(score, 1.0, 1.0e-9, "equal pages score SSIM 1"),
                        Change::Shifted => Refused::unless(score < 1.0, "a shifted marker lowers SSIM below 1"),
                    }?;
                    Ok(digest([score.to_bits().to_le_bytes()]))
                },
            )
            .pooled()
        }))
        .chain([1_000_u32, 100_000].into_iter().map(|count| {
            Case::new(
                Id::new("pdf-paths", "rectangles", Size::new(u64::from(count), "paths")),
                Throughput::Elements(u64::from(count)),
                move || {
                    let mut generator = ChaCha8Rng::seed_from_u64(SEED);
                    let rectangles = (0..count)
                        .map(|index| {
                            let origin = (f64::from(24 + 22 * (index % 25)), f64::from(24 + 18 * (index / 25 % 40)));
                            Rect::from_origin_size(origin, (f64::from(generator.random_range(4_u32..20)), f64::from(generator.random_range(4_u32..16))))
                        })
                        .collect::<Vec<_>>();
                    let sheets = rectangles.chunks(1_000).map(|chunk| sheet_page(chunk.iter().copied().map(filled).collect()));
                    let pages = must(NEVec::try_from_vec(sheets.collect()).ok_or("plan holds a page"));
                    Plan { pages: pages.len().get(), document: must(author(pages, &options(None))), count: rectangles.len(), area: rectangles.iter().map(Rect::area).sum() }
                },
                |plan| paths(&plan.document, 0..plan.pages, None, TOLERANCE),
                |plan, traced| {
                    let rectangles = traced
                        .as_ref()
                        .or_refuse("pdf paths")?
                        .iter()
                        .flat_map(|page| iter::chain(&page.elements, page.layers.iter().flat_map(|layer| &layer.elements)))
                        .filter_map(|element| match element {
                            Element::Fill { region, .. } => region.as_rect(),
                            Element::Stroke { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
                        })
                        .collect::<Vec<_>>();
                    Refused::equal(rectangles.len(), plan.count, "every authored rectangle traces as one rectangle")?;
                    let area = rectangles.iter().map(Rect::area).sum::<f64>();
                    Refused::near(area, plan.area, 1.0e-6 * plan.area, "traced rectangle areas sum to the authored total")?;
                    Ok(digest([rectangles.len().to_le_bytes(), area.to_bits().to_le_bytes()]))
                },
            )
            .pooled()
        }))
        .chain(PAGES.into_iter().map(move |count| {
            let (size, throughput) = page_extent(count);
            Case::new(
                Id::new("pdf-text", "spans", size),
                throughput,
                move || {
                    let (document, text) = specification(count);
                    Specification { document, pages: text.len(), expected: digest(text.iter().map(String::as_bytes)) }
                },
                |specification| extract(&specification.document, 0..specification.pages, PdfDocument::extract_spans),
                |specification, spans| {
                    let actual = lines(spans.as_ref().or_refuse("pdf extract")?)?;
                    Refused::equal(actual, specification.expected, "extracted text equals the content streams").map(|()| actual)
                },
            )
            .concurrent()
        }))
        .chain(iproduct!(Edit::VARIANTS, PAGES).map(move |(&edit, count)| {
            let (size, throughput) = page_extent(count);
            let id = Id::new("pdf-edit", edit.into(), size);
            match edit {
                Edit::Assemble => Case::new(
                    id,
                    throughput,
                    move || {
                        let (document, text) = specification(count);
                        let reversed = must(NEVec::try_from_vec((0..text.len()).rev().collect()).ok_or("assembly selects a page"));
                        Assembly { parts: nev![Part { document, pages: Some(reversed) }], pages: text.len(), expected: digest(text.iter().rev().map(String::as_bytes)) }
                    },
                    |assembly| assemble(&assembly.parts, APPLICATION),
                    |assembly, assembled| {
                        let document = assembled.as_ref().or_refuse("pdf assemble")?;
                        Refused::equal(document.pages().len(), assembly.pages, "assembled page count")?;
                        let actual = lines(&extract(document, 0..assembly.pages, PdfDocument::extract_spans).or_refuse("assembled text")?)?;
                        Refused::equal(actual, assembly.expected, "assembled pages follow the reversed selection").map(|()| actual)
                    },
                )
                .pooled(),
                Edit::Overlay => Case::new(
                    id,
                    throughput,
                    move || {
                        let [earlier, later] = [0, 1].map(|revision| must(author(Drawing::Linework.pages(count, revision), &options(None))));
                        Revisions { pages: earlier.pages().len(), earlier, later }
                    },
                    |revisions| overlay(&revisions.earlier, &revisions.later, (0..revisions.pages).map(|page| (page, page)), [OpaqueColor::new([1.0, 0.0, 0.0]), BLUE]),
                    |revisions, overlaid| {
                        let document = overlaid.as_ref().or_refuse("pdf overlay")?;
                        Refused::equal(document.pages().len(), revisions.pages, "overlay sheet count")?;
                        let probes = [
                            TITLE,
                            MARGIN,
                            CELL,
                            Probe { x: 60, y: 102, color: [u8::MAX, 0, 0], fact: "earlier-only marker takes the first revision color" },
                            Probe { x: 108, y: 102, color: [0, 0, u8::MAX], fact: "later-only marker takes the second revision color" },
                        ];
                        let colors = [0, revisions.pages - 1].into_iter().map(|page| probed(document, page, &probes)).collect::<Result<Vec<_>, _>>()?;
                        Ok(digest(colors.into_iter().flatten()))
                    },
                )
                .pooled(),
                Edit::SetFields => Case::new(
                    id,
                    throughput,
                    move || Fielding::new(count),
                    |fielding| set_fields(&fielding.document, APPLICATION, fielding.edits.iter().map(|(page, entry)| (*page, entry)), fielding.stamp),
                    |fielding, fielded| {
                        let revised = fielded.as_ref().or_refuse("pdf set_fields")?;
                        let original = fielding.document.data().as_ref();
                        let appended = revised.data().as_ref();
                        Refused::unless(appended.len() > original.len() && appended.starts_with(original), "fields append an incremental update")?;
                        let persisted = fields(revised, APPLICATION).or_refuse("persisted fields")?;
                        Refused::unless(persisted.iter().eq(fielding.edits.iter().map(|(_, entry)| entry)), "every page edit persists")?;
                        Ok(digest(persisted.iter().flat_map(|entry| entry.iter().flat_map(|(key, value)| [key.as_bytes(), value.as_bytes()]))))
                    },
                )
                .pooled(),
                Edit::Save => Case::per_call(
                    id,
                    throughput,
                    move || {
                        let Fielding { document, edits, stamp } = Fielding::new(count);
                        Saving {
                            document: must(set_fields(&document, APPLICATION, edits.iter().map(|(page, entry)| (*page, entry)), stamp)),
                            pages: edits.len(),
                            edits: edits.into_iter().map(|(_, entry)| entry).collect(),
                        }
                    },
                    |_| ChaCha8Rng::seed_from_u64(SEED),
                    |saving, mut generator| save(&saving.document, SaveOptions::full_rewrite(), &mut generator),
                    |saving, saved| {
                        let bytes = saved.as_ref().or_refuse("pdf save")?;
                        let reopened = Document::new(bytes.clone(), None).or_refuse("saved document reopens")?;
                        Refused::equal(reopened.pages().len(), saving.pages, "saved page count")?;
                        Refused::unless(fields(&reopened, APPLICATION).or_refuse("saved fields")? == saving.edits, "saved fields persist")?;
                        let mut structure = lopdf::Document::load_mem(bytes).or_refuse("saved structure")?;
                        Refused::unless(structure.prune_objects().is_empty(), "saved document holds reachable objects alone")?;
                        Ok(digest([structure.objects.len().to_le_bytes()]))
                    },
                ),
            }
        }))
        .chain(iproduct!(Archive::VARIANTS, PAGES).map(move |(&archive, count)| {
            let (size, throughput) = page_extent(count);
            let id = Id::new("pdf-archive", archive.into(), size);
            match archive {
                Archive::Validate => Case::new(
                    id,
                    throughput,
                    move || Archived::new(archive, count),
                    |archived| validate(&archived.document, [STANDARD]),
                    |_, validated| validated.as_deref().or_refuse("pdf validate").and_then(conformant),
                )
                .concurrent(),
                Archive::Convert => Case::new(
                    id,
                    throughput,
                    move || Archived::new(archive, count),
                    |archived| convert(&archived.document, PdfALevel::A2b, ConversionConfig::default()),
                    |archived, converted| {
                        let (document, _) = converted.as_ref().or_refuse("pdf convert")?;
                        Refused::equal(document.pages().len(), archived.pages, "converted page count")?;
                        validate(document, [STANDARD]).as_deref().or_refuse("converted validation").and_then(conformant)
                    },
                )
                .concurrent(),
            }
        }))
}
