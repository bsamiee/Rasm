use core::cell::RefCell;
use core::f64::consts::FRAC_PI_2;
use core::hint::black_box;
use core::{iter, mem};
use std::io::Cursor;
use std::sync::Arc;

use acadrust::entities::{Arc as CadArc, EntityType, Insert, Line, Spline, SplineFlags, Viewport};
use acadrust::objects::{Layout, ObjectType, PlotPaperUnits};
use acadrust::tables::BlockRecord;
use acadrust::{CadDocument, DwgReadOptions, DxfVersion, ReadOutcome, Vector3};
use kurbo::{PathEl, Point, Rect, Shape as _};
use rasm_bench::{assert_digest, must};
use rasm_drawing::Element;
use rasm_drawing::pages::{Layer, affine};
use rasm_dwg::linework::{Projection, layers};
use rasm_dwg::{Format, Reading, Unit, layouts, read, write};
use typed_floats::tf64::StrictlyPositiveFinite;
use xxhash_rust::xxh3::Xxh3;

use super::{Failure, Prepared, Regime, must_many, prepared};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
enum Shape {
    Line,
    Arc,
    Spline,
    Insert,
}

impl Shape {
    const fn code(self) -> u8 {
        match self {
            Self::Line => 1,
            Self::Arc => 2,
            Self::Spline => 3,
            Self::Insert => 4,
        }
    }

    fn of(index: u32, regime: Regime) -> Self {
        let shapes = match regime {
            Regime::Compact => [Self::Line, Self::Line, Self::Arc, Self::Insert],
            Regime::Complex => [Self::Line, Self::Arc, Self::Spline, Self::Insert],
        };
        shapes[must(usize::try_from(index % 4))]
    }

    fn entity(self, x: f64) -> EntityType {
        match self {
            Self::Line => EntityType::Line(Line::from_coords(x, 0.0, 0.0, x + 4.0, 0.0, 0.0)),
            Self::Arc => EntityType::Arc(CadArc::from_coords(x + 2.0, 2.0, 0.0, 2.0, 0.0, FRAC_PI_2)),
            Self::Spline => EntityType::Spline(Spline {
                degree: 2,
                flags: SplineFlags { rational: true, planar: true, ..SplineFlags::new() },
                knots: vec![0.0, 0.0, 0.0, 1.0, 1.0, 1.0],
                weights: vec![1.0, 0.75, 1.0],
                control_points: vec![Vector3::new(x, 0.0, 0.0), Vector3::new(x + 2.0, 4.0, 0.0), Vector3::new(x + 4.0, 0.0, 0.0)],
                ..Spline::new()
            }),
            Self::Insert => EntityType::Insert(Insert::new(BLOCK, Vector3::new(x, 0.0, 0.0))),
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const BLOCK: &str = "FACADE_MODULE";
const PAPER: &str = "Layout1";
const TOLERANCE: f64 = 0.001;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn block_shapes(regime: Regime) -> &'static [Shape] {
    match regime {
        Regime::Compact => &[Shape::Line, Shape::Arc],
        Regime::Complex => &[Shape::Line, Shape::Arc, Shape::Spline],
    }
}

fn model_count(count: u32, regime: Regime) -> u32 { count - 3 - must(u32::try_from(block_shapes(regime).len())) }

fn station(index: u32) -> f64 { 10.0 * f64::from(index) }

fn fixture(count: u32, regime: Regime) -> Arc<[u8]> {
    let mut document = CadDocument::with_version(DxfVersion::AC1032);
    document.header.insertion_units = Unit::Millimeters as i16;
    document.header.measurement = 1;
    document.reserve_entities(must(usize::try_from(count)));
    let block = BlockRecord { handle: document.allocate_handle(), block_entity_handle: document.allocate_handle(), block_end_handle: document.allocate_handle(), ..BlockRecord::new(BLOCK) };
    let owner = block.handle;
    document.block_records.add_or_replace(block);
    for &shape in block_shapes(regime) {
        let mut entity = shape.entity(0.0);
        entity.common_mut().owner_handle = owner;
        must(document.add_entity(entity));
    }
    for index in 0..model_count(count, regime) {
        must(document.add_entity(Shape::of(index, regime).entity(station(index))));
    }
    let layout = must(
        document
            .objects
            .values_mut()
            .find_map(|object| match object {
                ObjectType::Layout(layout) if layout.name == PAPER => Some(layout),
                _ => None,
            })
            .ok_or("paper layout"),
    );
    *layout = Layout {
        paper_width: 420.0,
        paper_height: 297.0,
        plot_margin_left: 0.0,
        plot_margin_bottom: 0.0,
        plot_rotation: 0,
        plot_origin_x: 0.0,
        plot_origin_y: 0.0,
        plot_scale_numerator: 1.0,
        plot_scale_denominator: 1.0,
        plot_paper_units: PlotPaperUnits::Millimeters.to_code(),
        ..mem::replace(layout, Layout::new(PAPER))
    };
    let overall = Viewport { id: 1, ..Viewport::with_size(Vector3::new(210.0, 148.5, 0.0), 420.0, 297.0) };
    must(document.add_entity_to_layout(EntityType::Viewport(Box::new(overall)), PAPER));
    let viewport = Viewport {
        id: 2,
        view_center: Vector3::new(station(model_count(count, regime)) / 2.0, 2.0, 0.0),
        view_height: station(model_count(count, regime)),
        ..Viewport::with_size(Vector3::new(210.0, 148.0, 0.0), 380.0, 240.0)
    };
    must(document.add_entity_to_layout(EntityType::Viewport(Box::new(viewport)), PAPER));
    must(document.add_entity_to_layout(EntityType::Line(Line::from_coords(10.0, 10.0, 0.0, 410.0, 10.0, 0.0)), PAPER));
    let mut sink = Cursor::new(Vec::new());
    must(write(&document, Format::Dwg, |_| false, &mut sink));
    let bytes = sink.into_inner();
    assert!(bytes.starts_with(b"AC1032"), "AC1032 file signature");
    Arc::from(bytes)
}

fn decoded(bytes: &Arc<[u8]>) -> ReadOutcome { must(read(Cursor::new(Arc::clone(black_box(bytes))), Reading { options: DwgReadOptions { failsafe: false, ..DwgReadOptions::default() }, .. })) }

fn verify_decoded(count: u32, regime: Regime, outcome: &ReadOutcome) -> u64 {
    fn source_entity(entity: &EntityType) -> (f64, Shape) {
        match entity {
            EntityType::Line(line) => {
                assert!((line.end.x - line.start.x - 4.0).abs() < 1.0e-9, "line width");
                assert!([line.start.y, line.end.y, line.start.z, line.end.z].into_iter().all(|coordinate| coordinate.abs() < 1.0e-9), "line baseline");
                (line.start.x, Shape::Line)
            }
            EntityType::Arc(arc) => {
                assert!((arc.radius - 2.0).abs() < 1.0e-9 && (arc.center.y - 2.0).abs() < 1.0e-9 && arc.center.z.abs() < 1.0e-9, "arc radius and center");
                assert!(arc.start_angle.abs() < 1.0e-9 && (arc.end_angle - FRAC_PI_2).abs() < 1.0e-9, "arc quarter sweep");
                (arc.center.x - 2.0, Shape::Arc)
            }
            EntityType::Spline(spline) => {
                assert!(spline.flags.rational && spline.degree == 2, "rational quadratic spline");
                let [start, middle, end] = &spline.control_points else {
                    return must(Err(Failure::SplineControlPoints));
                };
                assert!((middle.x - start.x - 2.0).abs() < 1.0e-9 && (middle.y - 4.0).abs() < 1.0e-9, "middle spline control point");
                assert!((end.x - start.x - 4.0).abs() < 1.0e-9 && end.y.abs() < 1.0e-9 && start.y.abs() < 1.0e-9, "spline endpoints");
                assert!([start.z, middle.z, end.z].into_iter().all(|coordinate| coordinate.abs() < 1.0e-9), "planar spline control points");
                for (name, observed, expected) in [("weights", spline.weights.as_slice(), [1.0, 0.75, 1.0].as_slice()), ("knots", spline.knots.as_slice(), [0.0, 0.0, 0.0, 1.0, 1.0, 1.0].as_slice())] {
                    assert_eq!(observed.len(), expected.len(), "rational spline {name} count");
                    assert!(iter::zip(observed, expected).all(|(got, want)| (got - want).abs() < 1.0e-9), "rational spline {name}");
                }
                (start.x, Shape::Spline)
            }
            EntityType::Insert(insert) => {
                assert_eq!(insert.block_name, BLOCK, "insert block reference");
                assert!(insert.insert_point.y.abs() < 1.0e-9 && insert.insert_point.z.abs() < 1.0e-9, "insert baseline");
                (insert.insert_point.x, Shape::Insert)
            }
            _ => must(Err(Failure::UnexpectedSourceEntity)),
        }
    }
    assert_eq!(outcome.document.header.insertion_units, Unit::Millimeters as i16, "decoded insertion units");
    assert!(outcome.stats.has_usable_drawing_data(), "decoded DWG records");
    assert!(!outcome.stats.recovered(), "DWG reader reported recovery");
    let mut model = outcome.document.model_space_entities().map(source_entity).collect::<Vec<_>>();
    model.sort_unstable_by(|(left, _), (right, _)| left.total_cmp(right));
    assert_eq!(model.len(), must(usize::try_from(model_count(count, regime))), "model-space entity count");
    let (mut expected, mut actual) = (Xxh3::new(), Xxh3::new());
    for (index, (x, shape)) in (0..model_count(count, regime)).zip(model) {
        assert!((x - station(index)).abs() < 1.0e-9, "model entity station {index}");
        expected.update(&station(index).to_bits().to_le_bytes());
        expected.update(&[Shape::of(index, regime).code()]);
        actual.update(&x.to_bits().to_le_bytes());
        actual.update(&[shape.code()]);
    }
    let mut block = outcome
        .document
        .entities_in_block(BLOCK)
        .map(source_entity)
        .map(|(x, shape)| {
            assert!(x.abs() < 1.0e-9, "block-local origin");
            shape
        })
        .collect::<Vec<_>>();
    block.sort_unstable();
    assert_eq!(block, block_shapes(regime), "block contains all source shapes");
    for (expected_shape, observed_shape) in iter::zip(block_shapes(regime), block) {
        expected.update(&[expected_shape.code()]);
        actual.update(&[observed_shape.code()]);
    }
    let paper = outcome.document.entities_in_block("*Paper_Space");
    let (overall, viewports, borders) = paper.fold((0_u32, 0_u32, 0_u32), |(overall, viewports, borders), entity| match entity {
        EntityType::Viewport(viewport) if viewport.id == 1 => (overall + 1, viewports, borders),
        EntityType::Viewport(viewport) if viewport.id == 2 => (overall, viewports + 1, borders),
        EntityType::Line(line) => {
            assert!((line.start - Vector3::new(10.0, 10.0, 0.0)).length() < 1.0e-9, "paper border start");
            assert!((line.end - Vector3::new(410.0, 10.0, 0.0)).length() < 1.0e-9, "paper border end");
            (overall, viewports, borders + 1)
        }
        _ => must(Err(Failure::UnexpectedPaperEntity)),
    });
    assert_eq!((overall, viewports, borders), (1, 1, 1), "DWG paper space must preserve both the overall and detail viewports and the border");
    let digest = actual.digest();
    must(assert_digest(expected.digest(), digest));
    digest
}

fn close(actual: Rect, expected: Rect) {
    assert!(
        [actual.x0 - expected.x0, actual.y0 - expected.y0, actual.x1 - expected.x1, actual.y1 - expected.y1].into_iter().all(|delta| delta.abs() <= TOLERANCE * 2.0),
        "expected bounds {expected}, got {actual}"
    );
}

pub(super) fn parse(count: u32, regime: Regime) -> Prepared {
    let bytes = fixture(count, regime);
    prepared(move || decoded(&bytes), move |outcome| verify_decoded(count, regime, outcome))
}

pub(super) fn expand(count: u32, regime: Regime) -> Prepared {
    fn verify_layers(count: u32, regime: Regime, layers: &[Layer]) -> u64 {
        fn expected_bounds(shape: Shape, x: f64) -> Rect {
            match shape {
                Shape::Line => Rect::new(x, 0.0, x + 4.0, 0.0),
                Shape::Arc => Rect::new(x + 2.0, 2.0, x + 4.0, 4.0),
                Shape::Spline => Rect::new(x, 0.0, x + 4.0, 12.0 / 7.0),
                Shape::Insert => must(Err(Failure::UnexpandedInsert)),
            }
        }
        let mut observed = layers
            .iter()
            .flat_map(|layer| &layer.elements)
            .map(|element| {
                let Element::Stroke { path, .. } = element else {
                    return must(Err(Failure::ExpectedStroke));
                };
                let shape = match (path.elements().iter().any(|command| matches!(command, PathEl::CurveTo(..))), path.elements().len()) {
                    (true, _) => Shape::Arc,
                    (false, 0..=2) => Shape::Line,
                    (false, _) => Shape::Spline,
                };
                (shape, path.bounding_box())
            })
            .collect::<Vec<_>>();
        let order = |(left_shape, left_bounds): &(Shape, Rect), (right_shape, right_bounds): &(Shape, Rect)| left_bounds.x0.total_cmp(&right_bounds.x0).then(left_shape.cmp(right_shape));
        observed.sort_unstable_by(order);
        let mut expected = (0..model_count(count, regime))
            .flat_map(|index| {
                let shape = Shape::of(index, regime);
                let shapes = match shape {
                    Shape::Insert => block_shapes(regime).to_vec(),
                    Shape::Line | Shape::Arc | Shape::Spline => vec![shape],
                };
                shapes.into_iter().map(move |expanded| (expanded, expected_bounds(expanded, station(index))))
            })
            .collect::<Vec<_>>();
        expected.sort_unstable_by(order);
        assert_eq!(observed.len(), expected.len(), "expanded stroke count");
        let (mut want, mut got) = (Xxh3::new(), Xxh3::new());
        for ((shape, bounds), (expected_shape, expected_bounds)) in iter::zip(observed, expected) {
            close(bounds, expected_bounds);
            want.update(&[expected_shape.code()]);
            got.update(&[shape.code()]);
            for (expected_coordinate, observed_coordinate) in iter::zip([expected_bounds.x0, expected_bounds.y0, expected_bounds.x1, expected_bounds.y1], [bounds.x0, bounds.y0, bounds.x1, bounds.y1])
            {
                want.update(&((expected_coordinate * 10.0).round() + 0.0).to_bits().to_le_bytes());
                got.update(&((observed_coordinate * 10.0).round() + 0.0).to_bits().to_le_bytes());
            }
        }
        let digest = got.digest();
        must(assert_digest(want.digest(), digest));
        digest
    }
    let outcome = decoded(&fixture(count, regime));
    let _verified = verify_decoded(count, regime, &outcome);
    let document = RefCell::new(outcome.document);
    let projection = Projection { tolerance: must(StrictlyPositiveFinite::new(TOLERANCE)), .. };
    prepared(
        move || {
            let mut drawing = black_box(&document).borrow_mut();
            let (_, model) = must_many(layers(&mut drawing, &projection));
            let layouts = must_many(layouts::pages(&mut drawing, &projection, None));
            (model, layouts)
        },
        move |(model, layouts)| {
            let digest = verify_layers(count, regime, model);
            let page = &must(layouts.iter().find(|(name, _)| name.as_ref() == PAPER).ok_or("projected layout")).1;
            assert!((page.size.width - 420.0).abs() < TOLERANCE && (page.size.height - 297.0).abs() < TOLERANCE, "paper size");
            assert_eq!(page.viewports.len(), 1, "one detail viewport in paper layout");
            let viewport = must(page.viewports.first().ok_or("projected viewport"));
            must(assert_digest(digest, verify_layers(count, regime, &viewport.layers)));
            close(must(viewport.boundary.as_ref().ok_or("viewport clip")).bounding_box(), Rect::new(20.0, 29.0, 400.0, 269.0));
            let mapped = *must(affine(viewport));
            let view_height = station(model_count(count, regime));
            let center = Point::new(view_height / 2.0, 2.0);
            for (model_point, paper_point) in [(center, Point::new(210.0, 149.0)), (center + (view_height, 0.0), Point::new(450.0, 149.0)), (center + (0.0, view_height), Point::new(210.0, -91.0))] {
                assert!((mapped * model_point).distance(paper_point) < TOLERANCE * 2.0, "viewport model-to-paper transform");
            }
            let mut paper = page.layers.iter().flat_map(|layer| &layer.elements);
            let Some(Element::Stroke { path, .. }) = paper.next() else {
                return must(Err(Failure::MissingPaperBorder));
            };
            assert!(paper.next().is_none(), "only one paper border");
            close(path.bounding_box(), Rect::new(10.0, 287.0, 410.0, 287.0));
            digest
        },
    )
}
