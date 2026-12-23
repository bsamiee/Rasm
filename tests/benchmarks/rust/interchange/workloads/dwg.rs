use core::f64::consts::FRAC_PI_2;
use core::{iter, slice};
use std::io::Cursor;

use acadrust::entities::{EntityType, Insert, Line, Spline, SplineFlags, Viewport};
use acadrust::objects::{ObjectType, PlotPaperUnits};
use acadrust::tables::BlockRecord;
use acadrust::{CadDocument, DwgReadOptions, DwgReader, DwgWriter, DxfVersion, Vector3};
use itertools::{Itertools as _, iproduct};
use kurbo::{Affine, PathEl, Point, Rect, Shape as _};
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, digest, must};
use rasm_drawing::pages::Layer;
use rasm_drawing::{Element, Path, PositiveLength};
use rasm_dwg::{Authoring, Projection, Unit, layouts};
use strum::VariantArray as _;
use typed_floats::tf64::StrictlyPositiveFinite;

// --- [VALUES] --------------------------------------------------------------------------

const BLOCK: &str = "FACADE_MODULE";
const ENTITIES: [u32; 2] = [250, 25_000];
const PAPER: &str = "Layout1";
const PAPER_SIZE: [f64; 2] = [420.0, 297.0];
const TOLERANCE: f64 = 0.001;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ENTITIES]

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
#[repr(u8)]
enum Stroke {
    Line = 1,
    Arc,
    Spline,
}

impl Stroke {
    fn entity(self, x: f64) -> EntityType {
        match self {
            Self::Line => EntityType::Line(Line::from_coords(x, 0.0, 0.0, x + 4.0, 0.0, 0.0)),
            Self::Arc => EntityType::Arc(acadrust::entities::Arc::from_coords(x + 2.0, 2.0, 0.0, 2.0, 0.0, FRAC_PI_2)),
            Self::Spline => EntityType::Spline(Spline {
                flags: SplineFlags { rational: true, planar: true, ..SplineFlags::new() },
                weights: vec![1.0, 0.75, 1.0],
                ..Spline::from_control_points(2, vec![Vector3::new(x, 0.0, 0.0), Vector3::new(x + 2.0, 4.0, 0.0), Vector3::new(x + 4.0, 0.0, 0.0)])
            }),
        }
    }
}

#[derive(Debug, Clone, Copy)]
enum Shape {
    Drawn(Stroke),
    Insert,
}

#[derive(Clone, Copy)]
struct Mix {
    cycle: [Shape; 4],
    block: &'static [Stroke],
}

impl Mix {
    fn document(self, model: u32, viewports: u32) -> CadDocument {
        let mut document = CadDocument::with_version(DxfVersion::AC1032);
        let unit = Unit::Millimeters;
        document.header.insertion_units = unit as i16;
        document.header.measurement = unit.measurement() as i16;
        document.reserve_entities(must(usize::try_from(model + viewports)) + self.block.len() + 2);
        let block = BlockRecord { handle: document.allocate_handle(), block_entity_handle: document.allocate_handle(), block_end_handle: document.allocate_handle(), ..BlockRecord::new(BLOCK) };
        let owner = block.handle;
        document.block_records.add_or_replace(block);
        self.block.iter().for_each(|stroke| {
            let mut entity = stroke.entity(0.0);
            entity.common_mut().owner_handle = owner;
            _ = must(document.add_entity(entity));
        });
        self.positioned(model).for_each(|(shape, x)| {
            _ = must(document.add_entity(match shape {
                Shape::Drawn(stroke) => stroke.entity(x),
                Shape::Insert => EntityType::Insert(Insert::new(BLOCK, Vector3::new(x, 0.0, 0.0))),
            }));
        });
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
        [layout.paper_width, layout.paper_height] = PAPER_SIZE;
        layout.plot_paper_units = PlotPaperUnits::Millimeters.to_code();
        let span = station(model);
        _ = must(document.add_entity_to_layout(
            EntityType::Viewport(Box::new(Viewport { id: 1, ..Viewport::with_size(Vector3::new(PAPER_SIZE[0] / 2.0, PAPER_SIZE[1] / 2.0, 0.0), PAPER_SIZE[0], PAPER_SIZE[1]) })),
            PAPER,
        ));
        frames(viewports).zip(2..).for_each(|((center, size), id)| {
            let detail = Viewport { id, view_center: Vector3::new(span / 2.0, 2.0, 0.0), view_height: span, ..Viewport::with_size(Vector3::new(center.x, center.y, 0.0), size.width, size.height) };
            _ = must(document.add_entity_to_layout(EntityType::Viewport(Box::new(detail)), PAPER));
        });
        _ = must(document.add_entity_to_layout(EntityType::Line(Line::from_coords(10.0, 10.0, 0.0, 410.0, 10.0, 0.0)), PAPER));
        let mut stream = Cursor::new(Vec::new());
        must(DwgWriter::write_to_writer(&mut stream, &document));
        stream.set_position(0);
        must(DwgReader::from_stream_with_options(stream, DwgReadOptions { failsafe: false, ..DwgReadOptions::default() }).read())
    }

    fn strokes(&self, model: u32) -> impl Iterator<Item = (Stroke, Rect)> {
        self.positioned(model).flat_map(move |(shape, x)| {
            let drawn = match shape {
                Shape::Drawn(stroke) => slice::from_ref(stroke),
                Shape::Insert => self.block,
            };
            drawn.iter().map(move |&stroke| {
                let bounds = match stroke {
                    Stroke::Line => Rect::new(x, 0.0, x + 4.0, 0.0),
                    Stroke::Arc => Rect::new(x + 2.0, 2.0, x + 4.0, 4.0),
                    Stroke::Spline => Rect::new(x, 0.0, x + 4.0, 12.0 / 7.0),
                };
                (stroke, bounds)
            })
        })
    }

    fn positioned(&self, model: u32) -> impl Iterator<Item = (&Shape, f64)> { self.cycle.iter().cycle().zip((0..model).map(station)) }
}

// --- [PROJECTION]

#[derive(Clone, Copy, strum::IntoStaticStr, strum::VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Content {
    Inserts,
    Splines,
}

#[derive(Clone)]
struct Drafted {
    document: CadDocument,
    projection: Projection,
    mix: Mix,
    model: u32,
    viewports: u32,
}

impl Drafted {
    fn new(mix: Mix, entities: u32, viewports: u32) -> Self {
        let model = entities - must(u32::try_from(mix.block.len())) - 2 - viewports;
        Self { document: mix.document(model, viewports), projection: projection(), mix, model, viewports }
    }
}

// --- [AUTHORING]

#[derive(Clone, Copy, strum::IntoStaticStr, strum::VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Encoding {
    Compact,
    Complex,
}

struct Sketched {
    layers: Vec<Layer>,
    unit: PositiveLength,
    authoring: Authoring,
    projection: Projection,
    mix: Mix,
    model: u32,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn traced(expected: &[(Stroke, Rect)], layers: &[Layer]) -> Result<u64, Refused> {
    let found = strokes(layers).process_results(|paths| {
        paths
            .map(|(path, bounds)| {
                let commands = path.elements();
                let stroke = match commands {
                    _ if commands.iter().any(|command| matches!(command, PathEl::CurveTo(..))) => Stroke::Arc,
                    [] | [_] | [_, _] => Stroke::Line,
                    _ => Stroke::Spline,
                };
                (stroke, bounds)
            })
            .sorted_by(ordered)
    })?;
    Refused::equal(found.len(), expected.len(), "stroke count with inserts expanded")?;
    iter::zip(found.as_slice(), expected).try_for_each(|(&(stroke, bounds), &(wanted, bound))| Refused::unless(stroke == wanted && close(bounds, bound), "stroke kind and curve bounds"))?;
    Ok(digest(found.flat_map(|(stroke, bounds)| [f64::from(stroke as u8), bounds.x0, bounds.y0, bounds.x1, bounds.y1]).map(|value| ((value * 10.0).round() + 0.0).to_le_bytes())))
}

fn strokes(layers: &[Layer]) -> impl Iterator<Item = Result<(&Path, Rect), Refused>> {
    layers.iter().flat_map(|layer| &layer.elements).map(|element| match element {
        Element::Stroke { path, .. } => Ok((path, path.bounding_box())),
        Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => Err(Refused::from("strokes alone")),
    })
}

fn ordered((left_stroke, left): &(Stroke, Rect), (right_stroke, right): &(Stroke, Rect)) -> core::cmp::Ordering { left.x0.total_cmp(&right.x0).then(left_stroke.cmp(right_stroke)) }

fn close(found: Rect, expected: Rect) -> bool {
    [found.x0 - expected.x0, found.y0 - expected.y0, found.x1 - expected.x1, found.y1 - expected.y1].into_iter().all(|delta| delta.abs() <= TOLERANCE * 2.0)
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn projection() -> Projection { Projection { tolerance: must(StrictlyPositiveFinite::new(TOLERANCE)), .. } }

fn frames(viewports: u32) -> impl Iterator<Item = (Point, kurbo::Size)> {
    let root = viewports.isqrt();
    let columns = root + u32::from(root * root < viewports);
    let (width, height) = ((PAPER_SIZE[0] - 20.0) / f64::from(columns), (PAPER_SIZE[1] - 40.0) / f64::from(viewports.div_ceil(columns)));
    let size = kurbo::Size::new(width - 10.0, height - 10.0);
    (0..viewports).map(move |index| (Point::new((f64::from(index % columns) + 0.5).mul_add(width, 10.0), (f64::from(index / columns) + 0.5).mul_add(height, 20.0)), size))
}

fn station(index: u32) -> f64 { 10.0 * f64::from(index) }

// --- [BENCHMARKS] ----------------------------------------------------------------------

pub(super) fn cases() -> impl Iterator<Item = Case> {
    use Shape::{Drawn, Insert};
    use Stroke::{Arc, Line, Spline};

    Case::mutating(
        iproduct!(Content::VARIANTS, ENTITIES),
        |(&content, entities)| Id::new("dwg-linework", content.into(), Size::new(u64::from(entities), "entities")),
        |(&content, entities)| {
            let cycle = match content {
                Content::Inserts => [Insert, Insert, Insert, Drawn(Line)],
                Content::Splines => [Drawn(Spline), Drawn(Spline), Drawn(Spline), Drawn(Line)],
            };
            Drafted::new(Mix { cycle, block: &[Line, Arc] }, entities, 1)
        },
        |drafted| drafted.projection.layers(&mut drafted.document),
        |drafted, found| {
            let (_, layers) = found.as_ref().map_err(Refused::joining("DWG linework"))?;
            traced(drafted.mix.strokes(drafted.model).sorted_by(ordered).as_slice(), layers)
        },
    )
    .chain(Case::mutating(
        [1_u32, 100],
        |viewports| Id::new("dwg-layouts", "viewports", Size::new(u64::from(viewports), "viewports")),
        |viewports| Drafted::new(Mix { cycle: [Drawn(Line), Drawn(Line), Drawn(Arc), Insert], block: &[Line, Arc] }, 500, viewports),
        |drafted| layouts::project_pages(&mut drafted.document, &drafted.projection, None),
        |drafted, found| {
            let pages = found.as_ref().map_err(Refused::joining("DWG layouts"))?;
            let (_, page) = pages.iter().find(|(name, _)| name.as_ref() == PAPER).or_refuse("paper layout page")?;
            Refused::unless((page.size.width - PAPER_SIZE[0]).abs() < TOLERANCE && (page.size.height - PAPER_SIZE[1]).abs() < TOLERANCE, "paper size")?;
            Refused::equal(page.viewports.len(), must(usize::try_from(drafted.viewports)), "one projected viewport per detail viewport")?;
            let (_, border) = strokes(&page.layers).exactly_one().ok().or_refuse("one paper border stroke")??;
            Refused::unless(close(border, Rect::new(10.0, PAPER_SIZE[1] - 10.0, 410.0, PAPER_SIZE[1] - 10.0)), "paper border")?;
            let expected = drafted.mix.strokes(drafted.model).sorted_by(ordered);
            let paper = Affine::translate((0.0, PAPER_SIZE[1])) * Affine::FLIP_Y;
            iter::zip(&page.viewports, frames(drafted.viewports))
                .map(|(viewport, (center, size))| {
                    let clip = viewport.boundary.as_ref().or_refuse("viewport clip")?.bounding_box();
                    Refused::unless(close(clip, paper.transform_rect_bbox(Rect::from_center_size(center, size))), "viewport clip on its paper frame")?;
                    traced(expected.as_slice(), &viewport.layers)
                })
                .process_results(|traced| digest(traced.map(u64::to_le_bytes)))
        },
    ))
    .chain(Case::consumed_per_call(
        iproduct!(Encoding::VARIANTS, ENTITIES),
        |(&encoding, elements)| Id::new("dwg-drawing", encoding.into(), Size::new(u64::from(elements), "elements")),
        |(&encoding, elements)| {
            let cycle = match encoding {
                Encoding::Compact => [Drawn(Line), Drawn(Line), Drawn(Arc), Drawn(Line)],
                Encoding::Complex => [Drawn(Line), Drawn(Arc), Drawn(Spline), Drawn(Spline)],
            };
            let mix = Mix { cycle, block: &[] };
            let mut document = mix.document(elements, 1);
            let projection = projection();
            let (unit, layers) = must(projection.layers(&mut document).map_err(Refused::joining("linework of the source drawing")));
            Sketched { layers, unit, authoring: Authoring { tolerance: must(StrictlyPositiveFinite::new(TOLERANCE)), .. }, projection, mix, model: elements }
        },
        |sketched| sketched.layers.clone(),
        |sketched, layers| sketched.authoring.author_layers(layers, sketched.unit),
        |sketched, found| {
            let mut document = found.map_err(Refused::joining("DWG drawing"))?;
            let (_, layers) = sketched.projection.layers(&mut document).map_err(Refused::joining("linework of the authored drawing"))?;
            let ordered = |left: &Rect, right: &Rect| left.x0.total_cmp(&right.x0).then(left.y1.total_cmp(&right.y1));
            let traced = strokes(&layers).process_results(|paths| paths.map(|(_, bounds)| bounds).sorted_by(ordered))?;
            let expected = sketched.mix.strokes(sketched.model).map(|(_, bounds)| bounds).sorted_by(ordered);
            Refused::equal(traced.len(), expected.len(), "read-back element count")?;
            iter::zip(traced.as_slice(), expected).try_for_each(|(&bounds, bound)| Refused::unless(close(bounds, bound), "read-back element bounds"))?;
            Ok(digest(traced.flat_map(|bounds| [bounds.x0, bounds.y0, bounds.x1, bounds.y1]).map(|value| ((value * 10.0).round() + 0.0).to_le_bytes())))
        },
    ))
}
