use core::fmt::Write as _;
use core::iter;
use std::collections::BTreeMap;
use std::sync::Arc;

use color::{OpaqueColor, Srgb};
use criterion::Throughput;
use image::RgbaImage;
use itertools::{Either, Itertools as _, iproduct};
use jiff::Timestamp;
use krilla::metadata::Metadata;
use kurbo::{Affine, Rect, Shape as _, Vec2};
use linebender_resource_handle::{Blob, FontData};
use linesweeper::FillRule;
use lopdf::{Dictionary, Object, Stream, dictionary};
use nonempty_collections::NEVec;
use pdf_oxide::PdfDocument;
use pdf_oxide::layout::TextSpan;
use rand::rngs::ChaCha8Rng;
use rand::{RngExt as _, SeedableRng as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_drawing::pages::{Layer, Page};
use rasm_drawing::regions::Region;
use rasm_drawing::strokes::Pen;
use rasm_drawing::text::{Glyph, GlyphRun};
use rasm_drawing::{Color, Element, Path, Placement, PositiveLength, Resolution, Target};
use rasm_pdf::Document;
use rasm_pdf::authoring::{Options, author};
use rasm_pdf::editing::assembly::{Part, assemble};
use rasm_pdf::extraction::{extract, paths};
use rasm_pdf::metadata::{fields, set_fields};
use rasm_pdf::proofs::overlay::{Overlay, Registration, overlay};
use rasm_pdf::proofs::{Raster, Renderer};
use skrifa::instance::LocationRef;
use skrifa::{FontRef, MetadataProvider as _};
use strum::{IntoStaticStr, VariantArray};
use typed_floats::as_const;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::f64::{Length, LinearNumberDensity};
use uom::si::length::point_computer;
use uom::si::linear_number_density::per_inch;

// --- [VALUES] --------------------------------------------------------------------------

const APPLICATION: &str = "specification";
const PAGES: [u32; 2] = [10, 1_000];
const POINTS: f32 = 9.0;
const PROBE_DPI: u32 = 72;
const PROOF_PAGES: u32 = 2;
const ROWS: usize = 48;
const SHEET: [u32; 2] = [612, 792];
const TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 0.05);

const BLACK: Color = Color::Srgb(OpaqueColor::new([0.0; 3]));
const BLUE: OpaqueColor<Srgb> = OpaqueColor::new([0.0, 0.0, 1.0]);

const CELL: Probe = Probe { x: 66, y: 146, color: [0; 3], fact: "survey cell fills black" };
const MARGIN: Probe = Probe { x: 18, y: 18, color: [u8::MAX; 3], fact: "margin stays white" };
const MARKER: Probe = Probe { x: 60, y: 102, color: [0; 3], fact: "revision marker fills black" };
const TITLE: Probe = Probe { x: 306, y: 732, color: [0; 3], fact: "title band fills black" };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DRAWINGS]

#[derive(Clone, Copy, IntoStaticStr, VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Drawing {
    Linework,
    Glyphs,
}

impl Drawing {
    fn pages(self, count: u32, revision: u32) -> NEVec<Page> {
        let frame = [filled(Rect::new(36.0, 708.0, 576.0, 756.0)), filled(Rect::from_origin_size((f64::from(48 + 48 * revision), 96.0), (24.0, 12.0)))];
        let pages = match self {
            Self::Linework => (0..count)
                .map(|sheet| {
                    let marks = (0..96_u32).flat_map(|cell| {
                        let area = Rect::from_origin_size((f64::from(48 + 66 * (cell % 8)), f64::from(132 + 46 * (cell / 8))), (f64::from(40 + sheet % 5), 28.0));
                        [filled(area), Element::Stroke {
                            path: must(Path::try_new(area.inflate(3.0, 3.0).to_path(0.1))),
                            pen: Pen { width: as_const!(PositiveFinite, 1.0), color: Color::Srgb(BLUE), .. },
                            linetype: None,
                        }]
                    });
                    sheet_page(iter::chain(frame.clone(), marks))
                })
                .collect(),
            Self::Glyphs => {
                let (embedded, info) = must(typst_kit::fonts::embedded().find(|(_, info)| info.family == "Libertinus Serif").ok_or("embedded fonts hold the survey family"));
                let face = FontData::new(Blob::new(Arc::new(embedded.data().clone())), embedded.index());
                let family: Arc<str> = Arc::from(info.family.as_str());
                let font = must(FontRef::from_index(face.data.data(), face.index));
                let charmap = font.charmap();
                let metrics = font.glyph_metrics(skrifa::instance::Size::new(POINTS), LocationRef::default());
                let size = must(StrictlyPositiveFinite::new(f64::from(POINTS)));
                let variations: Arc<[_]> = Arc::from([]);
                let mark = |sheet, row| {
                    let text = line(sheet, row, "masonry");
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
                            font: face.clone(),
                            family: family.clone(),
                            size,
                            variations: variations.clone(),
                            glyphs,
                            text: Arc::from(text),
                            placement: must(Placement::try_new(Affine::translate(Vec2::new(48.0, f64::from(132 + 11 * row))))),
                            target: Target::Model,
                        },
                        color: BLACK,
                        ..
                    }
                };
                (0..count).map(|sheet| sheet_page(iter::chain(frame.clone(), (0_u32..).take(ROWS).map(|row| mark(sheet, row))))).collect()
            }
        };
        must(NEVec::try_from_vec(pages).ok_or("survey holds a page"))
    }

    const fn probes(self) -> &'static [Probe] {
        match self {
            Self::Linework => &[TITLE, MARGIN, MARKER, CELL, Probe { x: 102, y: 146, color: [u8::MAX; 3], fact: "gap between cells stays white" }],
            Self::Glyphs => &[TITLE, MARGIN, MARKER],
        }
    }
}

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
    probes: &'static [Probe],
}

// --- [EXTRACTION]

struct Plan {
    document: Document,
    count: usize,
    area: f64,
}

impl Plan {
    fn new(count: u32) -> Self {
        let mut generator = ChaCha8Rng::seed_from_u64(7);
        let rectangles = (0..count).map(|index| {
            let origin = (f64::from(24 + 22 * (index % 25)), f64::from(24 + 18 * (index / 25 % 40)));
            Rect::from_origin_size(origin, (f64::from(generator.random_range(4_u32..20)), f64::from(generator.random_range(4_u32..16))))
        });
        let (pages, areas): (Vec<_>, Vec<_>) = rectangles
            .chunks(1_000)
            .into_iter()
            .map(|chunk| {
                let group = chunk.collect_vec();
                let area = group.iter().map(Rect::area).sum::<f64>();
                (sheet_page(group.into_iter().map(filled)), area)
            })
            .unzip();
        let pages = must(NEVec::try_from_vec(pages).ok_or("plan holds a page"));
        Self { document: must(author(pages, &options())), count: must(usize::try_from(count)), area: areas.into_iter().sum() }
    }
}

struct Specification {
    document: Document,
    pages: usize,
    expected: u64,
}

// --- [EDITING]

struct Assembly {
    part: Part,
    pages: usize,
    expected: u64,
}

struct PageMetadata {
    document: Document,
    edits: Vec<BTreeMap<Arc<str>, Arc<str>>>,
    stamp: Timestamp,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn probed(document: &Document, probes: &[Probe]) -> Result<u64, Refused> {
    let mut renderer = Renderer::new(document, &raster(PROBE_DPI)).or_refuse("probe renderer")?;
    [0, document.page_count() - 1]
        .into_iter()
        .flat_map(|page| match renderer.render(page, None).or_refuse("probe render") {
            Ok(rasterized) => Either::Left(probes.iter().map(move |probe| probe.sampled(PROBE_DPI, &rasterized.image))),
            Err(error) => Either::Right(iter::once(Err(error))),
        })
        .process_results(|colors| digest(colors))
}

fn lines(spans: &[Vec<TextSpan>]) -> Result<u64, Refused> {
    let [width, height] = SHEET.map(|side| side as f32);
    spans
        .iter()
        .map(|page| {
            Refused::equal(page.len(), ROWS, "each content-stream row extracts as one span")?;
            Refused::unless(
                page.iter().all(|span| {
                    let bounds = span.bbox;
                    (bounds.x - 36.0).abs() <= 3.0 && bounds.width > 0.0 && bounds.height > 0.0 && bounds.y >= 0.0 && bounds.x + bounds.width <= width && bounds.y + bounds.height <= height
                }),
                "spans keep the left margin inside the page",
            )?;
            Refused::unless(page.array_windows().all(|[upper, lower]| (12.0..=16.0).contains(&(upper.bbox.y - lower.bbox.y).abs())), "spans keep the 14-point row pitch")
                .map(|()| Iterator::intersperse(page.iter().map(|span| span.text.as_bytes()), b"\n".as_slice()))
        })
        .process_results(|pages| digest(pages.flatten()))
}

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [PAGE_SETUP]

fn options() -> Options {
    Options {
        application: Some(Arc::from(APPLICATION)),
        metadata: Metadata::new().title("Facade survey".to_owned()),
        created: Some(must("2026-06-15T12:00:00Z".parse())),
        fonts: Some(Arc::new(fontdb::Database::new())),
        tolerance: TOLERANCE,
        ..
    }
}

fn sheet_page(elements: impl IntoIterator<Item = Element>) -> Page {
    Page {
        size: kurbo::Size::new(f64::from(SHEET[0]), f64::from(SHEET[1])),
        unit: must(PositiveLength::try_new(Length::new::<point_computer>(1.0))),
        layers: vec![Layer { name: Arc::from("Survey"), elements: elements.into_iter().collect(), .. }],
        ..
    }
}

fn filled(rectangle: Rect) -> Element { Element::Fill { region: must(Region::new(rectangle, FillRule::NonZero, TOLERANCE)), color: BLACK, .. } }

fn raster(dpi: u32) -> Raster { Raster { resolution: must(Resolution::try_new(LinearNumberDensity::new::<per_inch>(f64::from(dpi)))), .. } }

// --- [CONTENT_STREAMS]

fn specification(pages: u32) -> (Document, Vec<String>) {
    let mut structure = lopdf::Document::with_version("1.7");
    let parent = must(structure.try_new_object_id());
    let font = must(structure.try_add_object(dictionary! { "Type" => "Font", "Subtype" => "Type1", "BaseFont" => "Courier" }));
    let (kids, text): (Vec<_>, Vec<_>) = (0..pages)
        .map(|page| {
            let mut operators = String::new();
            let text = (0_u32..)
                .take(ROWS)
                .map(|row| {
                    let entry = line(page, row, "masonry concrete");
                    must(writeln!(operators, "BT /F1 10 Tf 36 {} Td ({entry}) Tj ET", 750 - 14 * row));
                    entry
                })
                .join("\n");
            let mut content = Stream::new(Dictionary::new(), operators.into_bytes());
            must(content.compress());
            let contents = must(structure.try_add_object(content));
            let kid = must(structure.try_add_object(dictionary! {
                "Type" => "Page",
                "Parent" => parent,
                "MediaBox" => [0, 0, SHEET[0], SHEET[1]].map(|edge| Object::from(i64::from(edge))).to_vec(),
                "Resources" => dictionary! { "Font" => dictionary! { "F1" => font } },
                "Contents" => contents,
            }));
            (Object::Reference(kid), text)
        })
        .unzip();
    structure.set_object(parent, dictionary! { "Type" => "Pages", "Count" => must(i64::try_from(kids.len())), "Kids" => kids });
    let root = must(structure.try_add_object(dictionary! { "Type" => "Catalog", "Pages" => parent }));
    structure.trailer.set("Root", root);
    let mut bytes = Vec::new();
    must(structure.save_to(&mut bytes));
    (must(Document::new(bytes, None)), text)
}

fn line(sheet: u32, row: u32, material: &str) -> String { format!("P{sheet:03}-R{row:02} Section {} {material} tolerance {} mm", row + 1, 5 + row % 7) }

// --- [BENCHMARKS] ----------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    Case::new(
        iproduct!(Drawing::VARIANTS, PAGES),
        |(&drawing, count)| Id::new("pdf-author", drawing.into(), Size::new(u64::from(count), "pages")),
        |(&drawing, count)| Survey { pages: drawing.pages(count, 0), options: options(), drawing },
        |survey| author(&survey.pages, &survey.options),
        |survey, authored| {
            let document = authored.as_ref().or_refuse("pdf author")?;
            let pages = survey.pages.len().get();
            Refused::equal(document.page_count(), pages, "authored page count")?;
            match survey.drawing {
                Drawing::Linework => Ok(()),
                Drawing::Glyphs => Refused::unless(
                    extract(document, [0], PdfDocument::extract_text).or_refuse("authored text")?.first().is_some_and(|text| text.contains(&line(0, 0, "masonry"))),
                    "glyph runs extract to their text",
                ),
            }?;
            probed(document, survey.drawing.probes())
        },
    )
    .map(Case::pooled)
    .chain(Case::per_call(
        iproduct!(Drawing::VARIANTS, [36_u32, 360]),
        |(&drawing, dpi)| {
            let regime = match drawing {
                Drawing::Linework => "vector",
                Drawing::Glyphs => drawing.into(),
            };
            let pixels = SHEET.into_iter().map(|side| u64::from((side * dpi).div_ceil(72))).product::<u64>();
            (Id::new("pdf-render", regime, Size::new(u64::from(dpi), "dpi")), Throughput::Elements(u64::from(PROOF_PAGES) * pixels))
        },
        |(&drawing, dpi)| Proofs { document: must(author(drawing.pages(PROOF_PAGES, 0), &options())), raster: raster(dpi), dpi, probes: drawing.probes() },
        |proofs| 0..proofs.document.page_count(),
        |proofs, pages| {
            let mut renderer = Renderer::new(&proofs.document, &proofs.raster)?;
            pages.map(|page| renderer.render(page, None).map(|rendered| rendered.image)).collect::<Result<Vec<_>, _>>()
        },
        |proofs, rendered| {
            let images = rendered.as_ref().or_refuse("pdf render")?;
            Refused::equal(images.len(), proofs.document.page_count(), "rendered page count")?;
            let size = SHEET.map(|side| (side * proofs.dpi).div_ceil(72));
            Refused::unless(images.iter().all(|image| <[u32; 2]>::from(image.dimensions()) == size), "raster size follows the resolution")?;
            images.iter().flat_map(|image| proofs.probes.iter().map(|probe| probe.sampled(proofs.dpi, image))).process_results(|colors| digest(colors))
        },
    ))
    .chain(
        Case::new(
            [1_000_u32, 100_000],
            |count| Id::new("pdf-paths", "rectangles", Size::new(u64::from(count), "paths")),
            Plan::new,
            |plan| {
                paths(&plan.document, 0..plan.document.page_count(), None, TOLERANCE).and_then(|pages| pages.iter().map(rasm_pdf::extraction::geometry::Paths::elements).collect::<Result<Vec<_>, _>>())
            },
            |plan, traced| {
                let (count, area) = traced
                    .as_ref()
                    .or_refuse("pdf paths")?
                    .iter()
                    .flatten()
                    .filter_map(|element| match element {
                        Element::Fill { region, .. } => region.as_rect(),
                        Element::Stroke { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
                    })
                    .fold((0_usize, 0.0), |(count, area), rectangle| (count + 1, area + rectangle.area()));
                Refused::equal(count, plan.count, "every authored rectangle traces as one rectangle")?;
                Refused::near(area, plan.area, 1.0e-6 * plan.area, "traced rectangle areas sum to the authored total")?;
                Ok(digest([count.to_le_bytes(), area.to_bits().to_le_bytes()]))
            },
        )
        .map(Case::pooled),
    )
    .chain(Case::new(
        PAGES,
        |count| Id::new("pdf-text", "spans", Size::new(u64::from(count), "pages")),
        |count| {
            let (document, text) = specification(count);
            Specification { document, pages: text.len(), expected: digest(text.iter().map(String::as_bytes)) }
        },
        |specification| extract(&specification.document, 0..specification.pages, PdfDocument::extract_spans),
        |specification, spans| {
            let actual = lines(spans.as_ref().or_refuse("pdf extract")?)?;
            Refused::equal(actual, specification.expected, "extracted text equals the content streams").map(|()| actual)
        },
    ))
    .chain(
        Case::new(
            PAGES,
            |count| Id::new("pdf-edit", "assemble", Size::new(u64::from(count), "pages")),
            |count| {
                let (document, text) = specification(count);
                let reversed = must(NEVec::try_from_vec((0..text.len()).rev().collect()).ok_or("assembly selects a page"));
                Assembly { part: Part { document, pages: Some(reversed) }, pages: text.len(), expected: digest(text.iter().rev().map(String::as_bytes)) }
            },
            |assembly| assemble(nonempty_collections::iter::once(&assembly.part), APPLICATION),
            |assembly, assembled| {
                let document = assembled.as_ref().or_refuse("pdf assemble")?;
                Refused::equal(document.page_count(), assembly.pages, "assembled page count")?;
                let actual = lines(&extract(document, 0..assembly.pages, PdfDocument::extract_spans).or_refuse("assembled text")?)?;
                Refused::equal(actual, assembly.expected, "assembled pages follow the reversed selection").map(|()| actual)
            },
        )
        .map(Case::pooled),
    )
    .chain(
        Case::new(
            PAGES,
            |count| Id::new("pdf-edit", "overlay", Size::new(u64::from(count), "pages")),
            |count| [0, 1].map(|revision| must(author(Drawing::Linework.pages(count, revision), &options()))),
            |[earlier, later]| overlay([earlier, later], (0..earlier.page_count()).map(|page| Registration { pages: [page; 2], .. }), Overlay::Tinted([OpaqueColor::new([1.0, 0.0, 0.0]), BLUE])),
            |[earlier, _], overlaid| {
                let document = overlaid.as_ref().or_refuse("pdf overlay")?;
                Refused::equal(document.page_count(), earlier.page_count(), "overlay sheet count")?;
                let probes = [TITLE, MARGIN, CELL, Probe { x: 60, y: 102, color: [u8::MAX, 0, 0], fact: "earlier-only marker takes the first revision color" }, Probe {
                    x: 108,
                    y: 102,
                    color: [0, 0, u8::MAX],
                    fact: "later-only marker takes the second revision color",
                }];
                probed(document, &probes)
            },
        )
        .map(Case::pooled),
    )
    .chain(
        Case::new(
            PAGES,
            |count| Id::new("pdf-edit", "set-fields", Size::new(u64::from(count), "pages")),
            |pages| {
                let (document, _) = specification(pages);
                let edits = Vec::from_fn(document.page_count(), |page| BTreeMap::from([(Arc::from("sheet"), Arc::from(format!("A-{page:03}"))), (Arc::from("status"), Arc::from("issued"))]));
                PageMetadata { document, edits, stamp: must("2026-06-15T12:00:00Z".parse()) }
            },
            |metadata| set_fields(&metadata.document, APPLICATION, metadata.edits.iter().enumerate(), metadata.stamp),
            |metadata, fielded| {
                let revised = fielded.as_ref().or_refuse("pdf set_fields")?;
                let original = metadata.document.bytes();
                let appended = revised.bytes();
                Refused::unless(appended.len() > original.len() && appended.starts_with(original), "fields append an incremental update")?;
                let persisted = fields(revised, APPLICATION).or_refuse("persisted fields")?;
                Refused::unless(persisted == metadata.edits, "every page edit persists")?;
                Ok(digest(persisted.iter().flatten().flat_map(|(key, value)| [key.as_bytes(), value.as_bytes()])))
            },
        )
        .map(Case::pooled),
    )
}
