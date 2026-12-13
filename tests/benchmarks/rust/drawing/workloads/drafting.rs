use core::hint::black_box;
use core::iter;
use std::sync::Arc;

use enum_map::EnumMap;
use kurbo::{Point, Rect, Shape};
use linebender_resource_handle::Blob;
use nonempty_collections::{NEVec, nev};
use parlance::{FontFamily, GenericFamily};
use rasm_bench::{assert_digest, digest_chunks, must};
use rasm_drafting::dimensions::{self, Arrangement, Dimension, Linear, Measure, Orientation};
use rasm_drafting::notation::{self, Decimal, Increment, Subdivision};
use rasm_drafting::{Annotation, Arrowhead, Cell, Column, Content, Drawing, Head, IncludedAngle, Label, Lettering, Style, Table, Terminator, Typesetter, draw, leaders};
use rasm_drawing::{Cmyk, Color, Element, Pen, Placement, PositiveLength, Side};
use rust_decimal::Decimal as Dec;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length};
use uom::si::length::millimeter;

use super::{Case, Measurement, Prepared, tolerance, value};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Density {
    Spacious,
    Tight,
}

#[derive(Debug, Clone, Copy)]
enum Pagination {
    Continuous,
    Folded,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    let schedule = |count: u32, pagination: Pagination| {
        let mut setter = typesetter();
        let style = style();
        let header = ["MARK", "LEVEL", "TYPE", "WIDTH"];
        let body = (0..count).map(|row| [format!("D{row:04}"), format!("L{:02}", row % 25), format!("T{:03}", row % 200), format!("{} mm", 800 + 50 * (row % 12))]).collect::<Vec<_>>();
        let cell = |content: &str| Cell { content: Content::Label(Label { content: Arc::from(content), .. }), .. };
        let rows = NEVec::from((header.iter().map(|text| cell(text)).collect::<Vec<_>>(), body.iter().map(|row| row.iter().map(|text| cell(text)).collect::<Vec<_>>()).collect::<Vec<_>>()));
        let fixed = |width| Column { width: Some(must(PositiveFinite::new(width))), .. };
        let columns = match pagination {
            Pagination::Continuous => nev![fixed(15.0), fixed(15.0), fixed(15.0), fixed(20.0)],
            Pagination::Folded => nev![Column { .. }, fixed(15.0), Column { .. }, fixed(20.0)],
        };
        let height = match pagination {
            Pagination::Continuous => None,
            Pagination::Folded => Some(must(PositiveFinite::new(40.0))),
        };
        let rules = EnumMap::from_fn(|_| Some(pen(0.2)));
        let table = Annotation::Table(Box::new(Table { at: Point::ORIGIN, columns, rows, header: 1, rules, height }));
        Prepared::new(
            move || value(draw(&mut setter, black_box(&style), Placement::default(), [black_box(&table)])),
            |drawing| {
                let mut pages = drawing.mask.contours.iter().map(|contour| contour.path.bounding_box()).collect::<Vec<_>>();
                pages.sort_unstable_by(|left, right| left.x0.total_cmp(&right.x0));
                match pagination {
                    Pagination::Continuous => {
                        assert_eq!(pages.len(), 1, "an unrestricted schedule stays on one page");
                    }
                    Pagination::Folded => assert!(pages.len() > 1 && pages.iter().all(|page| page.height() < 40.0 + tolerance().get()), "bounded schedule must paginate inside its height limit"),
                }
                assert!(
                    pages.windows(2).all(|pair| (pair[1].x0 - pair[0].x1 - 0.5).abs() < tolerance().get() && (pair[0].width() - pair[1].width()).abs() < tolerance().get()),
                    "schedule pages remain disjoint with a uniform width and specified gap"
                );
                let epsilon = tolerance().get();
                let cells = drawing
                    .graphics
                    .iter()
                    .flat_map(|graphics| &graphics.masks)
                    .map(Shape::bounding_box)
                    .filter(|mask| !pages.iter().any(|page| [mask.x0 - page.x0, mask.y0 - page.y0, mask.x1 - page.x1, mask.y1 - page.y1].iter().all(|delta| delta.abs() < epsilon)))
                    .collect::<Vec<_>>();
                assert_eq!(cells.len(), (must(usize::try_from(count)) + pages.len()) * header.len(), "schedule draws all cells and a header in each page");
                assert!(cells.iter().all(|bounds| pages.iter().any(|page| page.inflate(epsilon, epsilon).contains_rect(*bounds))), "every cell is held by a page border");
                verify_nonoverlap(cells);
                let mut expected = body.iter().flatten().map(String::as_str).chain(iter::repeat_n(header, pages.len()).flatten()).collect::<Vec<_>>();
                let mut actual = labels(drawing).collect::<Vec<_>>();
                assert!(
                    actual.iter().copied().filter(|text| !header.contains(text)).eq(body.iter().flatten().map(String::as_str)),
                    "the schedule retains record and column order across page boundaries"
                );
                expected.sort_unstable();
                actual.sort_unstable();
                assert_eq!(actual, expected, "schedule text has neither dropped nor duplicated records");
                let digest = text_digest(actual);
                must(assert_digest(text_digest(expected), digest));
                digest
            },
        )
    };
    [50, 2_000].into_iter().flat_map(move |count| {
        [
            Case::new(format!("dimensions/spacious/{count}"), Measurement::Timing, move || chains(count, Density::Spacious)),
            Case::new(format!("dimensions/tight/{count}"), Measurement::Timing, move || chains(count, Density::Tight)),
            Case::new(format!("schedule/continuous/{count}"), Measurement::Timing, move || schedule(count, Pagination::Continuous)),
            Case::new(format!("schedule/paginated/{count}"), Measurement::Timing, move || schedule(count, Pagination::Folded)),
        ]
    })
}

fn typesetter() -> Typesetter {
    let fonts = typst_assets::fonts().map(|font| Blob::new(Arc::new(font)));
    value(Typesetter::new(fonts, [(GenericFamily::SansSerif, Arc::from("Libertinus Serif"))], []))
}

fn pen(width: f64) -> Pen { Pen { width: must(PositiveFinite::new(width)), color: Color::Cmyk(Cmyk { cyan: 0, magenta: 0, yellow: 0, black: 100 }), .. } }

fn style() -> Style {
    let pen = pen(0.2);
    let terminator =
        Terminator { size: must(PositiveFinite::new(3.0)), head: Head::Arrow { angle: must(IncludedAngle::try_new(Angle::new::<degree>(20.0))), arrowhead: Arrowhead::Filled }, pen: pen.clone() };
    Style {
        lettering: Lettering { family: FontFamily::Single(GenericFamily::SansSerif.into()), size: must(StrictlyPositiveFinite::new(1.0)), color: pen.color.clone(), .. },
        pen,
        gap: must(PositiveFinite::new(0.5)),
        linear: notation::Linear::Decimal { unit: notation::Unit::<Length>::new::<millimeter>(), decimal: Decimal { increment: must(Increment::try_new(Dec::new(1, 1))), .. }, .. },
        angular: notation::Angular::Sexagesimal { subdivision: Subdivision::Minute, decimal: Decimal { increment: must(Increment::try_new(Dec::ONE)), .. } },
        dimension: dimensions::Style { terminator: terminator.clone(), orientation: Orientation::Unidirectional, substitute: Some(Head::Dot), overshoot: must(PositiveFinite::new(1.5)), .. },
        leader: leaders::Style { terminator: terminator.clone(), landing: must(PositiveFinite::new(3.0)) },
        arrow: terminator,
        unit: must(PositiveLength::try_new(Length::new::<millimeter>(1.0))),
        tolerance: tolerance(),
    }
}

fn verify_nonoverlap(mut boxes: Vec<Rect>) {
    boxes.sort_unstable_by(|left, right| left.y0.total_cmp(&right.y0));
    let epsilon = tolerance().get();
    for (index, left) in boxes.iter().enumerate() {
        for right in boxes.iter().skip(index + 1).take_while(|right| right.y0 < left.y1 - epsilon) {
            assert!(left.x1.min(right.x1) - left.x0.max(right.x0) <= epsilon, "drafted label masks have intersecting interiors");
        }
    }
}

fn text_digest<'texts>(texts: impl IntoIterator<Item = &'texts str>) -> u64 { digest_chunks(texts.into_iter().flat_map(|text| [text.as_bytes(), &[0_u8]])) }

fn labels(drawing: &Drawing) -> impl Iterator<Item = &str> {
    drawing.graphics.iter().flat_map(|graphics| &graphics.elements).filter_map(|element| match element {
        Element::Glyphs { run, .. } => Some(run.text.as_ref()),
        Element::Stroke { .. } | Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
    })
}

fn chains(count: u32, density: Density) -> Prepared {
    let mut setter = typesetter();
    let style = style();
    let ranges = (0..count / 10)
        .map(|row| {
            (row * 10..row * 10 + 10)
                .scan(0.0_f64, |station, index| {
                    let left = *station;
                    *station += match density {
                        Density::Tight if index.is_multiple_of(3) => 6.0,
                        Density::Spacious | Density::Tight => 24.0 + f64::from(index % 4),
                    };
                    Some([left, *station])
                })
                .collect::<Vec<_>>()
        })
        .collect::<Vec<_>>();
    let chains = (0_u32..)
        .zip(&ranges)
        .map(|(row, spans)| {
            let origin = Point::new(0.0, 20.0 * f64::from(row));
            let ends = spans.iter().map(|&[_, right]| Point::new(right, origin.y)).collect::<Vec<_>>();
            Annotation::Dimension(Dimension {
                measure: Measure::Linear(Linear { origin, ends: must(NEVec::try_from_vec(ends).ok_or("nonempty dimension chain")), offset: 8.0, arrangement: Arrangement::Chain, .. }),
                ..
            })
        })
        .collect::<Vec<_>>();
    let expected = ranges.iter().flatten().map(|&[left, right]| format!("{:.1}", right - left)).collect::<Vec<_>>();
    Prepared::new(
        move || value(draw(&mut setter, black_box(&style), Placement::default(), black_box(&chains))),
        |drawing| {
            let actual = labels(drawing).collect::<Vec<_>>();
            assert_eq!(actual, expected.iter().map(String::as_str).collect::<Vec<_>>(), "each chained span emits its own measured dimension");
            let boxes = drawing.graphics.iter().flat_map(|graphics| &graphics.masks).map(Shape::bounding_box).collect::<Vec<_>>();
            assert_eq!(boxes.len(), must(usize::try_from(count)), "each span has exactly one independently placed text mask");
            assert_eq!(drawing.graphics.len(), must(usize::try_from(count / 10)), "each elevation row has one dimension chain");
            let epsilon = tolerance().get();
            for (row, (graphics, spans)) in (0_u32..).zip(iter::zip(&drawing.graphics, &ranges)) {
                assert_eq!(graphics.masks.len(), spans.len(), "each row must place exactly one mask per measured span");
                let line_y = f64::from(row).mul_add(20.0, 8.0);
                assert!(
                    iter::zip(&graphics.masks, spans).all(|(mask, &[left, right])| {
                        let bounds = mask.bounding_box();
                        bounds.x0 >= left - epsilon && bounds.x1 <= right + epsilon && (bounds.center().y - line_y).abs() < epsilon
                    }),
                    "every label fits within its measured span and is centered on its dimension line"
                );
            }
            verify_nonoverlap(boxes);
            let elements = || drawing.graphics.iter().flat_map(|graphics| &graphics.elements);
            assert_eq!(
                elements().filter(|element| matches!(element, Element::Clip { keep: Side::Outside, .. })).count(),
                must(usize::try_from(count)),
                "unidirectional dimensions break around the text masks"
            );
            let tight = ranges.iter().flatten().filter(|&&[left, right]| right - left < 8.0).count();
            let dots = elements().filter(|element| matches!(element, Element::Fill { region, .. } if region.area().abs() > 5.0)).count();
            assert_eq!(dots, tight * 2, "tight span terminators must substitute dots when arrows cannot fit");
            let digest = text_digest(actual);
            must(assert_digest(text_digest(expected.iter().map(String::as_str)), digest));
            digest
        },
    )
}
