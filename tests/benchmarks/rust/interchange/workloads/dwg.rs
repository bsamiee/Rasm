use core::f64::consts::FRAC_PI_2;
use core::{iter, mem};
use std::io::Cursor;
use std::sync::Arc;

use acadrust::entities::{Arc as CadArc, EntityType, Insert, Line, Spline, SplineFlags, Viewport};
use acadrust::objects::{Layout, ObjectType, PlotPaperUnits};
use acadrust::tables::BlockRecord;
use acadrust::{CadDocument, DwgReadOptions, DxfVersion, ReadOutcome, Vector3};
use itertools::{Itertools as _, iproduct};
use kurbo::{PathEl, Rect, Shape as _};
use nonempty_collections::NEVec;
use rasm_bench::{Case, Id, Refuse as _, Refused, Size, Throughput, digest, must};
use rasm_drawing::pages::{Layer, Page};
use rasm_drawing::{Element, Path, PositiveLength};
use rasm_dwg::linework::{Authoring, Projection, drawing, layers};
use rasm_dwg::{CadError, Format, Reading, Unit, layouts, read, write};
use strum::VariantArray as _;
use typed_floats::tf64::StrictlyPositiveFinite;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Stroke {
    Line,
    Arc,
    Spline,
}

impl Stroke {
    fn entity(self, x: f64) -> EntityType {
        match self {
            Self::Line => EntityType::Line(Line::from_coords(x, 0.0, 0.0, x + 4.0, 0.0, 0.0)),
            Self::Arc => EntityType::Arc(CadArc::from_coords(x + 2.0, 2.0, 0.0, 2.0, 0.0, FRAC_PI_2)),
            Self::Spline => EntityType::Spline(Spline {
                degree: 2,
                flags: SplineFlags { rational: true, planar: true, ..SplineFlags::new() },
                knots: KNOTS.to_vec(),
                weights: WEIGHTS.to_vec(),
                control_points: vec![Vector3::new(x, 0.0, 0.0), Vector3::new(x + 2.0, 4.0, 0.0), Vector3::new(x + 4.0, 0.0, 0.0)],
                ..Spline::new()
            }),
        }
    }

    fn bounds(self, x: f64) -> Rect {
        match self {
            Self::Line => Rect::new(x, 0.0, x + 4.0, 0.0),
            Self::Arc => Rect::new(x + 2.0, 2.0, x + 4.0, 4.0),
            Self::Spline => Rect::new(x, 0.0, x + 4.0, 12.0 / 7.0),
        }
    }

    fn traced(path: &Path) -> Self {
        match (path.elements().iter().any(|command| matches!(command, PathEl::CurveTo(..))), path.elements().len()) {
            (true, _) => Self::Arc,
            (false, 0..=2) => Self::Line,
            (false, _) => Self::Spline,
        }
    }

    const fn code(self) -> u8 {
        match self {
            Self::Line => 1,
            Self::Arc => 2,
            Self::Spline => 3,
        }
    }
}

#[derive(Clone, Copy, strum::IntoStaticStr, strum::VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Encoding {
    Compact,
    Complex,
}

impl Encoding {
    const fn mix(self) -> Mix {
        match self {
            Self::Compact => Mix { cycle: [Shape::LINE, Shape::LINE, Shape::ARC, Shape::Insert], block: &[Stroke::Line, Stroke::Arc] },
            Self::Complex => Mix { cycle: [Shape::LINE, Shape::ARC, Shape::SPLINE, Shape::Insert], block: &[Stroke::Line, Stroke::Arc, Stroke::Spline] },
        }
    }

    const fn flat(self) -> Mix {
        match self {
            Self::Compact => Mix { cycle: [Shape::LINE, Shape::LINE, Shape::ARC, Shape::LINE], block: &[] },
            Self::Complex => Mix { cycle: [Shape::LINE, Shape::ARC, Shape::SPLINE, Shape::SPLINE], block: &[] },
        }
    }
}

#[derive(Clone, Copy, strum::IntoStaticStr, strum::VariantArray)]
#[strum(serialize_all = "kebab-case")]
enum Content {
    Inserts,
    Splines,
}

impl Content {
    const fn mix(self) -> Mix {
        match self {
            Self::Inserts => Mix { cycle: [Shape::Insert, Shape::Insert, Shape::Insert, Shape::LINE], block: &[Stroke::Line, Stroke::Arc] },
            Self::Splines => Mix { cycle: [Shape::SPLINE, Shape::SPLINE, Shape::SPLINE, Shape::LINE], block: &[Stroke::Line, Stroke::Arc] },
        }
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENTITIES: [u32; 2] = [250, 25_000];
const VIEWPORTS: [u32; 2] = [1, 100];
const LAYOUT_ENTITIES: u32 = 500;
const KNOTS: [f64; 6] = [0.0, 0.0, 0.0, 1.0, 1.0, 1.0];
const WEIGHTS: [f64; 3] = [1.0, 0.75, 1.0];
const BLOCK: &str = "FACADE_MODULE";
const PAPER: &str = "Layout1";
const PAPER_SIZE: [f64; 2] = [420.0, 297.0];
const TOLERANCE: f64 = 0.001;
const NOISE: f64 = 1.0e-9;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Shape {
    Drawn(Stroke),
    Insert,
}

impl Shape {
    const ARC: Self = Self::Drawn(Stroke::Arc);
    const LINE: Self = Self::Drawn(Stroke::Line);
    const SPLINE: Self = Self::Drawn(Stroke::Spline);

    fn entity(self, x: f64) -> EntityType {
        match self {
            Self::Drawn(stroke) => stroke.entity(x),
            Self::Insert => EntityType::Insert(Insert::new(BLOCK, Vector3::new(x, 0.0, 0.0))),
        }
    }

    const fn code(self) -> u8 {
        match self {
            Self::Drawn(stroke) => stroke.code(),
            Self::Insert => 4,
        }
    }
}

#[derive(Clone, Copy)]
struct Mix {
    cycle: [Shape; 4],
    block: &'static [Stroke],
}

impl Mix {
    fn shape(self, index: u32) -> Shape { self.cycle[must(usize::try_from(index % 4))] }

    fn model(self, entities: u32, viewports: u32) -> u32 { entities - must(u32::try_from(self.block.len())) - 2 - viewports }

    fn strokes(self, model: u32) -> Vec<(Stroke, Rect)> {
        (0..model)
            .flat_map(|index| {
                let drawn = match self.shape(index) {
                    Shape::Drawn(stroke) => vec![stroke],
                    Shape::Insert => self.block.to_vec(),
                };
                drawn.into_iter().map(move |stroke| (stroke, stroke.bounds(station(index))))
            })
            .sorted_by(ordered)
            .collect()
    }

    fn document(self, model: u32, viewports: u32) -> CadDocument {
        let mut document = CadDocument::with_version(DxfVersion::AC1032);
        document.header.insertion_units = Unit::Millimeters as i16;
        document.header.measurement = 1;
        document.reserve_entities(must(usize::try_from(model)));
        let block = BlockRecord { handle: document.allocate_handle(), block_entity_handle: document.allocate_handle(), block_end_handle: document.allocate_handle(), ..BlockRecord::new(BLOCK) };
        let owner = block.handle;
        document.block_records.add_or_replace(block);
        self.block.iter().for_each(|stroke| {
            let mut entity = stroke.entity(0.0);
            entity.common_mut().owner_handle = owner;
            _ = must(document.add_entity(entity));
        });
        (0..model).for_each(|index| _ = must(document.add_entity(self.shape(index).entity(station(index)))));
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
            paper_width: PAPER_SIZE[0],
            paper_height: PAPER_SIZE[1],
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
        let span = station(model);
        _ = must(document.add_entity_to_layout(
            EntityType::Viewport(Box::new(Viewport { id: 1, ..Viewport::with_size(Vector3::new(PAPER_SIZE[0] / 2.0, PAPER_SIZE[1] / 2.0, 0.0), PAPER_SIZE[0], PAPER_SIZE[1]) })),
            PAPER,
        ));
        frames(viewports).zip(2..).for_each(|([x, y, width, height], id)| {
            let detail = Viewport { id, view_center: Vector3::new(span / 2.0, 2.0, 0.0), view_height: span, ..Viewport::with_size(Vector3::new(x, y, 0.0), width, height) };
            _ = must(document.add_entity_to_layout(EntityType::Viewport(Box::new(detail)), PAPER));
        });
        _ = must(document.add_entity_to_layout(EntityType::Line(Line::from_coords(10.0, 10.0, 0.0, 410.0, 10.0, 0.0)), PAPER));
        document
    }

    fn decoded(self, model: u32, viewports: u32, outcome: &ReadOutcome) -> Result<u64, Refused> {
        Refused::unless(
            outcome.document.header.insertion_units == Unit::Millimeters as i16 && outcome.stats.has_usable_drawing_data() && !outcome.stats.recovered(),
            "millimetre drawing read without recovery",
        )?;
        let placed = Iterator::try_collect::<Vec<_>>(&mut outcome.document.model_space_entities().map(sourced))?.into_iter().sorted_by(|(left, _), (right, _)| left.total_cmp(right)).collect_vec();
        Refused::equal(placed.len(), must(usize::try_from(model)), "model-space entity count")?;
        iter::zip(0..model, &placed).try_for_each(|(index, &(x, shape))| Refused::unless((x - station(index)).abs() < NOISE && shape == self.shape(index), "model entity station and kind"))?;
        let block = Iterator::try_collect::<Vec<_>>(&mut outcome.document.entities_in_block(BLOCK).map(sourced))?;
        Refused::unless(block.iter().all(|&(x, _)| x.abs() < NOISE), "block entities at the block origin")?;
        Refused::unless(block.iter().map(|&(_, shape)| shape).sorted().eq(self.block.iter().map(|&stroke| Shape::Drawn(stroke)).sorted()), "block holds every source shape")?;
        let paper = outcome.document.entities_in_block("*Paper_Space").try_fold([0_u32; 3], |[overall, details, borders], entity| match entity {
            EntityType::Viewport(viewport) if viewport.id == 1 => Ok([overall + 1, details, borders]),
            EntityType::Viewport(_) => Ok([overall, details + 1, borders]),
            EntityType::Line(line) if (line.start - Vector3::new(10.0, 10.0, 0.0)).length() < NOISE && (line.end - Vector3::new(410.0, 10.0, 0.0)).length() < NOISE =>
                Ok([overall, details, borders + 1]),
            _ => Err(Refused::from("paper entity of a source kind")),
        })?;
        Refused::unless(paper == [1, viewports, 1], "overall viewport, detail viewports and border")?;
        Ok(digest(placed.iter().map(|&(x, shape)| [x, f64::from(shape.code())]).chain(block.iter().map(|&(_, shape)| [0.0, f64::from(shape.code())])).flatten().map(|value| value.to_le_bytes())))
    }

    fn traced(self, model: u32, layers: &[Layer]) -> Result<u64, Refused> {
        let found = strokes(layers)?.into_iter().map(|(path, bounds)| (Stroke::traced(path), bounds)).sorted_by(ordered).collect_vec();
        let expected = self.strokes(model);
        Refused::equal(found.len(), expected.len(), "stroke count with inserts expanded")?;
        iter::zip(&found, &expected).try_for_each(|((stroke, bounds), (wanted, bound))| Refused::unless(stroke == wanted && close(*bounds, *bound), "stroke kind and curve bounds"))?;
        Ok(digest(found.iter().flat_map(|&(stroke, bounds)| [f64::from(stroke.code()), bounds.x0, bounds.y0, bounds.x1, bounds.y1]).map(|value| ((value * 10.0).round() + 0.0).to_le_bytes())))
    }
}

struct Encoded {
    bytes: Arc<[u8]>,
    mix: Mix,
    model: u32,
}

impl Encoded {
    fn new(mix: Mix, entities: u32) -> Self {
        let model = mix.model(entities, 1);
        Self { bytes: encoded(&mix.document(model, 1)), mix, model }
    }

    fn read(&self) -> Result<ReadOutcome, CadError> { read(Cursor::new(Arc::clone(&self.bytes)), reading()) }

    fn check(&self, found: &Result<ReadOutcome, CadError>) -> Result<u64, Refused> { self.mix.decoded(self.model, 1, found.as_ref().or_refuse("DWG read")?) }
}

struct Authored {
    document: CadDocument,
    mix: Mix,
    model: u32,
}

impl Authored {
    fn new(mix: Mix, entities: u32) -> Self {
        let model = mix.model(entities, 1);
        Self { document: mix.document(model, 1), mix, model }
    }

    fn write(&self) -> Result<Vec<u8>, CadError> {
        let mut sink = Cursor::new(Vec::new());
        write(&self.document, Format::Dwg, |_| false, &mut sink).map(|()| sink.into_inner())
    }

    fn check(&self, found: &Result<Vec<u8>, CadError>) -> Result<u64, Refused> {
        let bytes = found.as_ref().or_refuse("DWG write")?;
        Refused::unless(bytes.starts_with(b"AC1032"), "AC1032 file signature")?;
        self.mix.decoded(self.model, 1, &read(Cursor::new(bytes.clone()), reading()).or_refuse("DWG read of the written file")?)
    }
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
        let model = mix.model(entities, viewports);
        Self { document: must(read(Cursor::new(encoded(&mix.document(model, viewports))), reading())).document, projection: projection(), mix, model, viewports }
    }

    fn layers(&mut self) -> Result<(PositiveLength, Vec<Layer>), NEVec<CadError>> { layers(&mut self.document, &self.projection) }

    fn pages(&mut self) -> Result<Vec<(Arc<str>, Page)>, NEVec<CadError>> { layouts::pages(&mut self.document, &self.projection, None) }

    fn traced(&self, found: &Result<(PositiveLength, Vec<Layer>), NEVec<CadError>>) -> Result<u64, Refused> {
        let (_, layers) = found.as_ref().map_err(|errors| Refused::joined("DWG linework", errors))?;
        self.mix.traced(self.model, layers)
    }

    fn paged(&self, found: &Result<Vec<(Arc<str>, Page)>, NEVec<CadError>>) -> Result<u64, Refused> {
        let pages = found.as_ref().map_err(|errors| Refused::joined("DWG layouts", errors))?;
        let (_, page) = pages.iter().find(|(name, _)| name.as_ref() == PAPER).or_refuse("paper layout page")?;
        Refused::unless((page.size.width - PAPER_SIZE[0]).abs() < TOLERANCE && (page.size.height - PAPER_SIZE[1]).abs() < TOLERANCE, "paper size")?;
        Refused::equal(page.viewports.len(), must(usize::try_from(self.viewports)), "one projected viewport per detail viewport")?;
        let traced = Iterator::try_collect::<Vec<_>>(&mut iter::zip(&page.viewports, frames(self.viewports)).map(|(viewport, [x, y, width, height])| {
            let clip = viewport.boundary.as_ref().or_refuse("viewport clip")?.bounding_box();
            let framed = Rect::new(x - width / 2.0, PAPER_SIZE[1] - (y + height / 2.0), x + width / 2.0, PAPER_SIZE[1] - (y - height / 2.0));
            Refused::unless(close(clip, framed), "viewport clip on its paper frame")?;
            self.mix.traced(self.model, &viewport.layers)
        }))?;
        let border = match page.layers.iter().flat_map(|layer| &layer.elements).collect_vec().as_slice() {
            [Element::Stroke { path, .. }] => Some(path.bounding_box()),
            _ => None,
        }
        .or_refuse("one paper border stroke")?;
        Refused::unless(close(border, Rect::new(10.0, PAPER_SIZE[1] - 10.0, 410.0, PAPER_SIZE[1] - 10.0)), "paper border")?;
        Ok(digest(traced.into_iter().map(u64::to_le_bytes)))
    }
}

struct Sketched {
    layers: Vec<Layer>,
    unit: PositiveLength,
    authoring: Authoring,
    projection: Projection,
    mix: Mix,
    model: u32,
}

impl Sketched {
    fn new(mix: Mix, elements: u32) -> Self {
        let mut document = must(read(Cursor::new(encoded(&mix.document(elements, 1))), reading())).document;
        let (unit, layers) = must(layers(&mut document, &projection()).map_err(|errors| Refused::joined("linework of the source drawing", errors)));
        Self { layers, unit, authoring: Authoring { tolerance: must(StrictlyPositiveFinite::new(TOLERANCE)), .. }, projection: projection(), mix, model: elements }
    }

    fn check(&self, found: &Result<CadDocument, NEVec<CadError>>) -> Result<u64, Refused> {
        let mut document = found.as_ref().map_err(|errors| Refused::joined("DWG drawing", errors))?.clone();
        let (_, layers) = layers(&mut document, &self.projection).map_err(|errors| Refused::joined("linework of the authored drawing", errors))?;
        let traced = strokes(&layers)?.into_iter().map(|(_, bounds)| bounds).sorted_by(|left, right| left.x0.total_cmp(&right.x0).then(left.y1.total_cmp(&right.y1))).collect_vec();
        let expected = self.mix.strokes(self.model).into_iter().map(|(_, bounds)| bounds).sorted_by(|left, right| left.x0.total_cmp(&right.x0).then(left.y1.total_cmp(&right.y1))).collect_vec();
        Refused::equal(traced.len(), expected.len(), "read-back element count")?;
        iter::zip(&traced, &expected).try_for_each(|(&bounds, &bound)| Refused::unless(close(bounds, bound), "read-back element bounds"))?;
        Ok(digest(traced.iter().flat_map(|bounds| [bounds.x0, bounds.y0, bounds.x1, bounds.y1]).map(|value| ((value * 10.0).round() + 0.0).to_le_bytes())))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn cases() -> impl Iterator<Item = Case> {
    let reads = iproduct!(Encoding::VARIANTS, ENTITIES).map(|(&encoding, entities)| {
        Case::new(
            Id::new("dwg-read", encoding.into(), Size::new(u64::from(entities), "entities")),
            Throughput::Elements(u64::from(entities)),
            move || Encoded::new(encoding.mix(), entities),
            Encoded::read,
            Encoded::check,
        )
        .pooled()
    });
    let linework = iproduct!(Content::VARIANTS, ENTITIES).map(|(&content, entities)| {
        Case::mutating(
            Id::new("dwg-linework", content.into(), Size::new(u64::from(entities), "entities")),
            Throughput::Elements(u64::from(entities)),
            move || Drafted::new(content.mix(), entities, 1),
            Drafted::layers,
            Drafted::traced,
        )
    });
    let layouts = VIEWPORTS.into_iter().map(|viewports| {
        Case::mutating(
            Id::new("dwg-layouts", "viewports", Size::new(u64::from(viewports), "viewports")),
            Throughput::Elements(u64::from(viewports)),
            move || Drafted::new(Encoding::Compact.mix(), LAYOUT_ENTITIES, viewports),
            Drafted::pages,
            Drafted::paged,
        )
    });
    let drawings = iproduct!(Encoding::VARIANTS, ENTITIES).map(|(&encoding, elements)| {
        Case::per_call(
            Id::new("dwg-drawing", encoding.into(), Size::new(u64::from(elements), "elements")),
            Throughput::Elements(u64::from(elements)),
            move || Sketched::new(encoding.flat(), elements),
            |sketched| sketched.layers.clone(),
            |sketched, layers| drawing(layers, sketched.unit, &sketched.authoring),
            Sketched::check,
        )
    });
    let writes = iproduct!(Encoding::VARIANTS, ENTITIES).map(|(&encoding, entities)| {
        Case::new(
            Id::new("dwg-write", encoding.into(), Size::new(u64::from(entities), "entities")),
            Throughput::Elements(u64::from(entities)),
            move || Authored::new(encoding.mix(), entities),
            Authored::write,
            Authored::check,
        )
        .pooled()
    });
    reads.chain(linework).chain(layouts).chain(drawings).chain(writes)
}

fn station(index: u32) -> f64 { 10.0 * f64::from(index) }

fn reading() -> Reading { Reading { options: DwgReadOptions { failsafe: false, ..DwgReadOptions::default() }, .. } }

fn projection() -> Projection { Projection { tolerance: must(StrictlyPositiveFinite::new(TOLERANCE)), .. } }

fn encoded(document: &CadDocument) -> Arc<[u8]> {
    let mut sink = Cursor::new(Vec::new());
    must(write(document, Format::Dwg, |_| false, &mut sink));
    Arc::from(sink.into_inner())
}

fn frames(viewports: u32) -> impl Iterator<Item = [f64; 4]> {
    let root = viewports.isqrt();
    let columns = root + u32::from(root * root < viewports);
    let (width, height) = ((PAPER_SIZE[0] - 20.0) / f64::from(columns), (PAPER_SIZE[1] - 40.0) / f64::from(viewports.div_ceil(columns)));
    (0..viewports).map(move |index| [(f64::from(index % columns) + 0.5).mul_add(width, 10.0), (f64::from(index / columns) + 0.5).mul_add(height, 20.0), width - 10.0, height - 10.0])
}

fn sourced(entity: &EntityType) -> Result<(f64, Shape), Refused> {
    match entity {
        EntityType::Line(line) => Refused::unless(
            ((line.end.x - line.start.x) - 4.0).abs() < NOISE && [line.start.y, line.end.y, line.start.z, line.end.z].iter().all(|coordinate| coordinate.abs() < NOISE),
            "line width and baseline",
        )
        .map(|()| (line.start.x, Shape::LINE)),
        EntityType::Arc(arc) => Refused::unless(
            (arc.radius - 2.0).abs() < NOISE && (arc.center.y - 2.0).abs() < NOISE && arc.center.z.abs() < NOISE && arc.start_angle.abs() < NOISE && (arc.end_angle - FRAC_PI_2).abs() < NOISE,
            "arc radius, center and quarter sweep",
        )
        .map(|()| (arc.center.x - 2.0, Shape::ARC)),
        EntityType::Spline(spline) => match spline.control_points.as_slice() {
            [start, middle, end] => Refused::unless(
                spline.flags.rational
                    && spline.degree == 2
                    && (middle.x - start.x - 2.0).abs() < NOISE
                    && (middle.y - 4.0).abs() < NOISE
                    && (end.x - start.x - 4.0).abs() < NOISE
                    && [start.y, end.y, start.z, middle.z, end.z].iter().all(|coordinate| coordinate.abs() < NOISE)
                    && spline.weights.len() == WEIGHTS.len()
                    && iter::zip(&spline.weights, WEIGHTS).all(|(found, stated)| (found - stated).abs() < NOISE)
                    && spline.knots.len() == KNOTS.len()
                    && iter::zip(&spline.knots, KNOTS).all(|(found, stated)| (found - stated).abs() < NOISE),
                "rational quadratic spline control points, weights and knots",
            )
            .map(|()| (start.x, Shape::SPLINE)),
            _ => Err(Refused::from("three spline control points")),
        },
        EntityType::Insert(insert) =>
            Refused::unless(insert.block_name == BLOCK && insert.insert_point.y.abs() < NOISE && insert.insert_point.z.abs() < NOISE, "insert of the module block on the baseline")
                .map(|()| (insert.insert_point.x, Shape::Insert)),
        _ => Err(Refused::from("model entity of a source kind")),
    }
}

fn strokes(layers: &[Layer]) -> Result<Vec<(&Path, Rect)>, Refused> {
    Iterator::try_collect(&mut layers.iter().flat_map(|layer| &layer.elements).map(|element| match element {
        Element::Stroke { path, .. } => Ok((path, path.bounding_box())),
        _ => Err(Refused::from("strokes alone")),
    }))
}

fn ordered((left_stroke, left): &(Stroke, Rect), (right_stroke, right): &(Stroke, Rect)) -> core::cmp::Ordering { left.x0.total_cmp(&right.x0).then(left_stroke.cmp(right_stroke)) }

fn close(found: Rect, expected: Rect) -> bool {
    [found.x0 - expected.x0, found.y0 - expected.y0, found.x1 - expected.x1, found.y1 - expected.y1].into_iter().all(|delta| delta.abs() <= TOLERANCE * 2.0)
}
