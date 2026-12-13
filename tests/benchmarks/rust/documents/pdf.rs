use core::cell::OnceCell;
use core::iter;
use core::num::TryFromIntError;
use std::collections::BTreeMap;
use std::sync::Arc;

use color::OpaqueColor;
use itertools::Itertools as _;
use krilla::configure::Archival;
use krilla::metadata::Metadata;
use kurbo::{Rect, Size};
use linesweeper::FillRule;
use lopdf::{Dictionary, Object, Stream, dictionary};
use nonempty_collections::{NEVec, nev};
use pdf_oxide::PdfDocument;
use pdf_oxide::compliance::PdfALevel;
use pdf_oxide::editor::SaveOptions;
use pdf_oxide::layout::TextSpan;
use rand::SeedableRng as _;
use rand::rngs::StdRng;
use rasm_bench::{assert_digest, digest_chunks, must};
use rasm_drawing::pages::{Layer, Page};
use rasm_drawing::{Color, Element, LineworkError, PositiveLength, PositiveLengthError, Region, Resolution, ResolutionError};
use rasm_pdf::{Document, Options, Part, PdfError, Raster, Standard, Standards, Verdict, assemble, author, claims, extract, fields, overlay, render, save, set_fields, validate};
use typed_floats::InvalidNumber;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::f64::{Length, LinearNumberDensity};
use uom::si::length::point_computer;
use uom::si::linear_number_density::per_inch;
use xxhash_rust::xxh3::xxh3_64;

use crate::Runner;
use crate::regime::Regime;

// --- [CONSTANTS] -----------------------------------------------------------------------

const APPLICATION: &str = "specification";

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum PdfBenchError {
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error(transparent)]
    Lopdf(#[from] lopdf::Error),
    #[error(transparent)]
    Pdf(#[from] PdfError),
    #[error(transparent)]
    Linework(#[from] LineworkError),
    #[error(transparent)]
    Number(#[from] InvalidNumber),
    #[error(transparent)]
    Length(#[from] PositiveLengthError),
    #[error(transparent)]
    Resolution(#[from] ResolutionError),
    #[error(transparent)]
    Timestamp(#[from] jiff::Error),
    #[error(transparent)]
    Int(#[from] TryFromIntError),
    #[error("expected one archival verdict")]
    ArchivalVerdict,
    #[error("survey must contain at least one page")]
    EmptySurvey,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn benchmarks(profile: &mut Runner<'_>) {
    const PAGE_ROWS: u32 = 48;
    const STANDARD: Standard = Standard::Archival(PdfALevel::A2b);
    let specification =
        |page: u32| (0..PAGE_ROWS).map(|row| format!("P{page:03}-R{row:02} Section {} masonry concrete tolerance {} mm", row + 1, 5 + row.rem_euclid(7))).collect::<Vec<_>>().join("\n");
    let specification_pdf = |detail: Regime, text: &[String]| -> Result<Document, PdfBenchError> {
        let mut pdf = lopdf::Document::with_version("1.7");
        let parent = pdf.try_new_object_id()?;
        let font = pdf.try_add_object(dictionary! { "Type" => "Font", "Subtype" => "Type1", "BaseFont" => "Courier" })?;
        let children = text
            .iter()
            .map(|page| {
                let stream = page.lines().zip(0..PAGE_ROWS).format_with("", |(line, row), emit| emit(&format_args!("BT /F1 10 Tf 36 {} Td ({line}) Tj ET\n", 750 - row * 14))).to_string();
                let mut content_stream = Stream::new(Dictionary::new(), stream.into_bytes());
                if matches!(detail, Regime::Hard) {
                    content_stream.compress()?;
                }
                let content = pdf.try_add_object(content_stream)?;
                pdf.try_add_object(dictionary! {
                    "Type" => "Page", "Parent" => parent,
                    "MediaBox" => vec![Object::from(0), Object::from(0), Object::from(612), Object::from(792)],
                    "Resources" => dictionary! { "Font" => dictionary! { "F1" => font } },
                    "Contents" => content,
                })
                .map(Object::Reference)
            })
            .collect::<Result<Vec<_>, _>>()?;
        pdf.set_object(parent, dictionary! { "Type" => "Pages", "Count" => i64::try_from(children.len())?, "Kids" => children });
        let root = pdf.try_add_object(dictionary! { "Type" => "Catalog", "Pages" => parent })?;
        pdf.trailer.set("Root", root);
        let mut bytes = Vec::new();
        pdf.save_to(&mut bytes)?;
        Ok(Document::new(bytes, None)?)
    };
    let extracted = |spans: &[Vec<TextSpan>]| -> Result<u64, PdfBenchError> {
        let text = spans
            .iter()
            .map(|page| {
                assert_eq!(page.len(), usize::try_from(PAGE_ROWS)?, "content-stream rows retained");
                assert!(
                    page.iter().all(|span| {
                        let bounds = span.bbox;
                        bounds.x.is_finite()
                            && bounds.y.is_finite()
                            && bounds.width > 0.0
                            && bounds.height > 0.0
                            && (bounds.x - 36.0).abs() <= 3.0
                            && bounds.y >= 0.0
                            && bounds.x + bounds.width <= 612.0
                            && bounds.y + bounds.height <= 792.0
                    }),
                    "text boxes preserve the generated left margin and remain within the page"
                );
                assert!(page.windows(2).all(|rows| (12.0..=16.0).contains(&(rows[0].bbox.y - rows[1].bbox.y).abs())), "text boxes preserve the 14-point row spacing");
                Ok::<_, PdfBenchError>(page.iter().map(|span| span.text.as_str()).collect::<Vec<_>>().join("\n"))
            })
            .collect::<Result<Vec<_>, _>>()?;
        Ok(digest_chunks(text.iter().map(String::as_bytes)))
    };
    for (detail, pages) in [Regime::Easy, Regime::Hard].into_iter().cartesian_product([10_u32, 200]) {
        let regime = format!("{}-{pages}p", detail.name());
        let count = u64::from(pages);
        let indices = 0..must(usize::try_from(pages));
        let words = (0..pages).map(specification).collect::<Vec<_>>();
        let document = OnceCell::new();
        let document = || document.get_or_init(|| must(specification_pdf(detail, &words)));
        let expected = digest_chunks(words.iter().map(String::as_bytes));

        profile.case(
            "pdf/extract-text-bbox",
            &regime,
            count,
            || (),
            |()| must(extract(document(), indices.clone(), PdfDocument::extract_spans)),
            |spans| {
                let actual = must(extracted(spans));
                must(assert_digest(expected, actual));
                actual
            },
        );

        let reversed = must(NEVec::try_from_vec(indices.clone().rev().collect()).ok_or("page selection"));
        let reversed_digest = digest_chunks(words.iter().rev().map(String::as_bytes));
        profile.case(
            "pdf/assemble-reversed",
            &regime,
            count,
            || (),
            |()| must(assemble(nev![Part { document: document().clone(), pages: Some(reversed.clone()) }], APPLICATION)),
            |assembled| {
                assert_eq!(assembled.pages().len(), indices.len(), "assembled page count");
                let spans = must(extract(assembled, indices.clone(), PdfDocument::extract_spans));
                let actual = must(extracted(&spans));
                must(assert_digest(reversed_digest, actual));
                actual
            },
        );

        let edits = indices.clone().map(|page| (page, BTreeMap::<Arc<str>, Arc<str>>::from([(Arc::from("sheet"), Arc::from(format!("A-{page:03}"))), (Arc::from("status"), Arc::from("issued"))]))).collect::<Vec<_>>();
        let stamp = must("2026-06-15T12:00:00Z".parse::<jiff::Timestamp>());
        profile.case(
            "pdf/incremental-save",
            &regime,
            count,
            || StdRng::seed_from_u64(7),
            |mut generator| {
                let revised = must(set_fields(document(), APPLICATION, edits.iter().map(|(index, fields)| (*index, fields)), stamp));
                must(save(&revised, SaveOptions::incremental(), &mut generator))
            },
            |bytes| {
                let original = document().data();
                assert!(bytes.starts_with(original.as_ref()) && bytes.len() > original.as_ref().len(), "incremental save must append to original bytes");
                let reopened = must(Document::new(bytes.clone(), None));
                assert_eq!(reopened.pages().len(), indices.len(), "incremental page count");
                let persisted = must(fields(&reopened, APPLICATION));
                assert!(persisted.iter().eq(edits.iter().map(|(_, entry)| entry)), "incremental fields preserve every page edit");
                digest_chunks(persisted.iter().flat_map(|entry| entry.iter().flat_map(|(key, value)| [key.as_bytes(), b"\0", value.as_bytes(), b"\0"])))
            },
        );

        let archived = OnceCell::new();
        let archived = || {
            archived.get_or_init(|| {
                let archival = must(drawing_pdf(detail, pages, 0, Some(Archival::A2_B)));
                assert_eq!(archival.pages().len(), indices.len(), "authored survey extent");
                assert_eq!(must(claims(&archival)), [STANDARD], "authored PDF declares the requested archival standard");
                archival
            })
        };
        profile.case(
            "pdf/pdfa2b",
            &regime,
            count,
            || (),
            |()| must(validate(archived(), [STANDARD])),
            |verdict| {
                let result = must(match verdict {
                    [Verdict::Archival(result)] => Ok(result),
                    [] | [Verdict::Accessibility(_) | Verdict::Press(_)] | [_, _, ..] => Err(PdfBenchError::ArchivalVerdict),
                });
                assert!(result.level == PdfALevel::A2b && result.is_compliant && result.errors.is_empty(), "PDF/A-2b conformance");
                xxh3_64(format!("{}{}:{}", result.level.xmp_part(), result.level.conformance(), result.is_compliant).as_bytes())
            },
        );

        let revisions = OnceCell::new();
        let revisions = || revisions.get_or_init(|| [0, 1].map(|revision| must(drawing_pdf(detail, pages, revision, None))));
        profile.case(
            "pdf/overlay",
            &regime,
            count,
            || (),
            |()| {
                let [before, after] = revisions();
                must(overlay(before, after, indices.clone().map(|index| (index, index)), [OpaqueColor::new([1.0, 0.0, 0.0]), OpaqueColor::new([0.0, 0.0, 1.0])]))
            },
            |overlaid| must(check_overlay(overlaid, detail, indices.len())),
        );
    }
}

fn drawing_pdf(detail: Regime, pages: u32, revision: u32, archival: Option<Archival>) -> Result<Document, PdfBenchError> {
    let tolerance = StrictlyPositiveFinite::new(0.05)?;
    let unit = PositiveLength::try_new(Length::new::<point_computer>(1.0))?;
    let pages = (0..pages)
        .map(|sheet| {
            let details = match detail {
                Regime::Easy => 48,
                Regime::Hard => 192,
            };
            let elements = (0..details)
                .map(|index: u32| {
                    let cell = index % 48;
                    let x = 24.0_f64.mul_add(f64::from(cell.rem_euclid(8)), 12.0) + if index < 48 { 0.0 } else { 12.0 };
                    let y = f64::from(index / 48).mul_add(4.0, 24.0_f64.mul_add(f64::from(cell / 8), 12.0));
                    let displacement = if cell == 1 { f64::from(revision) * 8.0 } else { 0.0 };
                    let width = match (index < 48, cell) {
                        (false, _) => 3.0,
                        (true, 0) => 10.0,
                        (true, _) => 8.0 + f64::from(sheet.rem_euclid(5)),
                    };
                    let region = Region::new(Rect::new(x, y + displacement, x + width, y + displacement + 5.0), FillRule::NonZero, tolerance)?;
                    Ok::<_, LineworkError>(Element::Fill { region, color: Color::Srgb(OpaqueColor::new([0.0; 3])), .. })
                })
                .collect::<Result<Vec<_>, _>>()?;
            Ok::<_, LineworkError>(Page { size: Size::new(216.0, 168.0), unit, layers: vec![Layer { name: Arc::from("Plan"), elements, .. }], .. })
        })
        .collect::<Result<Vec<_>, _>>()?;
    let options = Options {
        application: Arc::from(APPLICATION),
        metadata: Metadata::new().title("Architectural facade survey".to_owned()),
        standards: Standards { archival, .. },
        created: "2026-06-15T12:00:00Z[UTC]".parse()?,
        fonts: Arc::new(fontdb::Database::new()),
        tolerance,
        ..
    };
    Ok(author(NEVec::try_from_vec(pages).ok_or(PdfBenchError::EmptySurvey)?, &options)?)
}

fn check_overlay(document: &Document, detail: Regime, pages: usize) -> Result<u64, PdfBenchError> {
    assert_eq!(document.pages().len(), pages, "overlay sheet count");
    let raster = Raster { resolution: Resolution::try_new(LinearNumberDensity::new::<per_inch>(72.0))?, .. };
    let shared = (0_u32..48).filter(|&cell| cell != 1).flat_map(|cell| {
        let (x, y) = (12 + 24 * (cell % 8), 12 + 24 * (cell / 8));
        let extra = matches!(detail, Regime::Hard).then_some([(x + 13, y + 6), (x + 13, y + 10), (x + 13, y + 14)]);
        iter::once((x + 2, y + 2)).chain(extra.into_iter().flatten()).map(|at| (at, [0, 0, 0]))
    });
    let moved = [((39, 14), [255, 0, 0]), ((39, 22), [0, 0, 255]), ((5, 5), [255, 255, 255])];
    let hard = matches!(detail, Regime::Hard).then_some([((49, 18), [255, 0, 0]), ((49, 26), [0, 0, 0]), ((49, 34), [0, 0, 255])]);
    let probes = shared.chain(moved).chain(hard.into_iter().flatten()).collect::<Vec<_>>();
    let samples = (0..pages)
        .map(|page| {
            let image = render(document, page, &raster)?;
            assert_eq!(image.dimensions(), (216, 168), "overlay page size");
            Ok::<_, PdfError>(
                probes
                    .iter()
                    .map(|&((x, y), expected)| {
                        let [r, g, b, alpha] = image.get_pixel(x, y).0;
                        let actual = [r, g, b];
                        assert!(iter::zip(actual, expected).all(|(channel, wanted)| channel.abs_diff(wanted) < 30) && alpha == 255, "revision overlay color at page {page}, ({x}, {y})");
                        actual.map(|channel| if channel >= 128 { 255 } else { 0 })
                    })
                    .collect::<Vec<_>>(),
            )
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(digest_chunks(samples.into_iter().flatten()))
}
