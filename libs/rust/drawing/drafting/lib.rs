#![feature(array_try_map, cmp_minmax, const_result_trait_fn, const_trait_impl, default_field_values, deref_patterns, float_conversions, integer_casts, mut_restriction)]

use core::borrow::Borrow;
use core::f64::consts::FRAC_1_SQRT_2;
use core::{fmt, iter};
use std::sync::Arc;

use color::{AlphaColor, Srgb};
use imagesize::{ImageError, ImageSize};
use kurbo::{Affine, BezPath, Circle, Line, ParamCurve as _, ParamCurveArclen as _, ParamCurveDeriv as _, PathEl, PathSeg, Point, Rect, Shape, Size, Triangle, Vec2};
use linesweeper::{BinaryOp, FillRule};
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use parlance::{FontFamily, FontFeature, ParseFontFamilyError};
use rasm_drawing::{Anchor, Baseline, Color, Element, FontStyle, FontWeight, Linetype, LineworkError, Path, Pen, Placement, PositiveLength, Region, regions, transform};
use skrifa::ScaleError;
use strict_num::NormalizedF64;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use typed_floats::{InvalidNumber, as_const, tf32};
use uom::si::angle::radian;
use uom::si::f64::{Angle, Length};
use uom::si::ratio::ratio;
use validated::Validated;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Arrowhead {
    Filled,
    Closed,
    Open,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Lookup {
    Family,
    Slot,
    Element,
    Sheet,
    Viewport,
    Layer,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Defect {
    #[display("was never registered")]
    Unregistered,
    #[display("declares no positive cap height")]
    CapHeight,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
#[display(rename_all = "lowercase")]
pub enum Feature {
    Gradient,
    Pattern,
    Mask,
    Filter,
    Blend,
    Opacity,
    Stroke,
    Font,
    #[display("text layout")]
    Layout,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Geometry {
    #[display("points coincide or span no direction")]
    Coincident,
    #[display("lines are parallel")]
    Parallel,
    #[display("span is no longer than its gaps")]
    Gap,
    #[display("extent is not positive and finite")]
    Extent,
    #[display("domain spans no values")]
    Domain,
    #[display("station lies outside its line")]
    Station,
    #[display("spans columns the table lacks or another cell holds")]
    Overlap,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, derive_more::Display)]
pub enum Subject {
    #[display("item {_0}")]
    Item(usize),
    #[display("{lookup} {name}")]
    Named { lookup: Lookup, name: Arc<str> },
    #[display("cell at row {row}, column {column}")]
    Cell { row: usize, column: usize },
}

// --- [MODELS] --------------------------------------------------------------------------

#[nutype::nutype(validate(predicate = |&angle: &Angle| angle.is_normal() && angle.is_sign_positive() && angle < Angle::HALF_TURN), derive(Debug, Clone, Copy, PartialEq))]
pub struct IncludedAngle(Angle);

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Head {
    Arrow { angle: IncludedAngle, arrowhead: Arrowhead },
    Oblique,
    Dot,
    Origin,
    Datum,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Terminator {
    pub size: PositiveFinite,
    pub head: Head,
    pub pen: Pen,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Lettering {
    pub family: FontFamily<'static>,
    pub size: StrictlyPositiveFinite,
    pub weight: FontWeight = FontWeight::NORMAL,
    pub width: tf32::StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, f32, parlance::FontWidth::NORMAL.ratio()),
    pub style: FontStyle = FontStyle::Normal,
    pub line_height: Option<PositiveFinite> = None,
    pub features: Vec<FontFeature> = Vec::new(),
    pub color: Color,
    pub opacity: NormalizedF64 = NormalizedF64::ONE,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Style {
    pub pen: Pen,
    pub lettering: Lettering,
    pub gap: PositiveFinite,
    pub linear: notation::Linear,
    pub angular: notation::Angular,
    pub dimension: dimensions::Style,
    pub leader: leaders::Style,
    pub arrow: Terminator,
    pub unit: PositiveLength,
    pub tolerance: StrictlyPositiveFinite,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Content {
    Label(Label),
    Symbol(Instance),
    Control(FeatureControl),
}

#[derive(Debug, Clone)]
pub enum Annotation {
    Note(Note),
    Dimension(dimensions::Dimension),
    FeatureControl(FeatureControl),
    Leader(leaders::Leader),
    Mark(Box<Mark>),
    Symbol(Instance),
    Legend(Legend),
    Table(Box<Table>),
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct Graphics {
    pub elements: Vec<Element> = Vec::new(),
    pub masks: Vec<Region> = Vec::new(),
}

impl FromIterator<Self> for Graphics {
    fn from_iter<I>(iter: I) -> Self
    where I: IntoIterator<Item = Self> {
        let (elements, masks): (Vec<_>, Vec<_>) = iter.into_iter().map(|Self { elements, masks }| (elements, masks)).unzip();
        Self { elements: elements.into_iter().flatten().collect(), masks: masks.into_iter().flatten().collect() }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Drawing {
    pub graphics: Vec<Graphics>,
    pub mask: Region,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum DraftingError {
    #[error(transparent)]
    Linework(#[from] LineworkError),
    #[error(transparent)]
    Svg(#[from] usvg::Error),
    #[error("font {position} holds no readable face")]
    Font { position: usize },
    #[error("font family list {list} fails to parse")]
    Stack { list: Arc<str>, source: ParseFontFamilyError },
    #[error("no {lookup} named {name}")]
    Unknown { lookup: Lookup, name: Arc<str> },
    #[error("face {index} {defect}")]
    Face { index: u32, defect: Defect },
    #[error("glyph {glyph} draws no outline")]
    Outline { glyph: u32, source: ScaleError },
    #[error("{0}")]
    Geometry(Geometry),
    #[error("{0} lies outside the linework model")]
    Unsupported(Feature),
    #[error("tolerance leaves its range once scaled")]
    Tolerance(#[from] InvalidNumber),
    #[error(transparent)]
    Image(#[from] ImageError),
    #[error("raster of {} by {} pixels spans no placeable extent", .0.width, .0.height)]
    Raster(ImageSize),
    #[error("viewport {name} sits on sheets {} and {}", sheets[0], sheets[1])]
    Duplicate { name: Arc<str>, sheets: [Arc<str>; 2] },
    #[error("{subject}")]
    Within { subject: Subject, source: Box<Self> },
}

impl DraftingError {
    fn linework(errors: NEVec<LineworkError>) -> NEVec<Self> { errors.into_nonempty_iter().map(Self::from).collect() }
}

impl From<DraftingError> for NEVec<DraftingError> {
    fn from(value: DraftingError) -> Self { Self::new(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn draw<I>(typesetter: &mut Typesetter, style: &Style, placement: Placement, annotations: I) -> Result<Drawing, NEVec<DraftingError>>
where I: IntoIterator<Item: Borrow<Annotation>> {
    let graphics = indexed::<_, Vec<_>, _>(annotations.into_iter().map(|annotation| match annotation.borrow() {
        Annotation::Note(note) => text::draw(typesetter, style, placement, note),
        Annotation::Dimension(dimension) => dimensions::draw(typesetter, style, placement, dimension),
        Annotation::FeatureControl(control) => tolerances::draw(typesetter, style, placement, control),
        Annotation::Leader(leader) => leaders::draw(typesetter, style, placement, leader),
        Annotation::Mark(mark) => marks::draw(typesetter, style, placement, mark),
        Annotation::Symbol(instance) => symbols::draw(typesetter, style, placement, instance),
        Annotation::Legend(legend) => legends::draw(typesetter, style, placement, legend),
        Annotation::Table(table) => tables::draw(typesetter, style, placement, table),
    }))?;
    let mask = regions::boolean(&Region::default(), graphics.iter().flat_map(|drawn| &drawn.masks), BinaryOp::Union, style.tolerance).map_err(DraftingError::from)?;
    Ok(Drawing { graphics, mask })
}

fn drawn(typesetter: &mut Typesetter, style: &Style, placement: Placement, content: &Content, at: Point, anchor: Anchor, baseline: Baseline) -> Result<Graphics, NEVec<DraftingError>> {
    let base = placement.inverse() * at;
    match content {
        Content::Label(label) => text::labelled(typesetter, style, label, at, Vec2::new(1.0, 0.0), anchor, baseline),
        Content::Symbol(instance) => symbols::draw(typesetter, style, placement, &Instance { at: base, ..instance.clone() }),
        Content::Control(control) => tolerances::draw(typesetter, style, placement, &FeatureControl { at: base, ..control.clone() }).and_then(|frame| {
            let middle = bounds(&frame, Affine::IDENTITY).center().y;
            transformed(frame, Affine::translate((0.0, at.y - middle)))
        }),
    }
}

fn within<T>(subject: &Subject, result: Result<T, NEVec<DraftingError>>) -> Validated<T, DraftingError> {
    result.map_or_else(|errors| Validated::Fail(errors.into_nonempty_iter().map(|source| DraftingError::Within { subject: subject.clone(), source: Box::new(source) }).collect()), Validated::Good)
}

fn indexed<T, C, I>(results: I) -> Result<C, NEVec<DraftingError>>
where
    C: FromIterator<T>,
    I: IntoIterator<Item = Result<T, NEVec<DraftingError>>>,
{
    results.into_iter().enumerate().map(|(index, result)| within(&Subject::Item(index), result)).collect::<Validated<C, _>>().ok()
}

const fn validated<T>(result: Result<T, NEVec<DraftingError>>) -> Validated<T, DraftingError> { result.map_or_else(Validated::Fail, Validated::Good) }

fn joined<E, G>(elements: E, graphics: G) -> Result<Graphics, NEVec<DraftingError>>
where
    E: IntoIterator<Item = Result<Element, DraftingError>>,
    G: IntoIterator<Item = Result<Graphics, NEVec<DraftingError>>>,
{
    iter::once(elements.into_iter().collect::<Validated<Vec<_>, _>>().map(|elements| Graphics { elements, .. })).chain(graphics.into_iter().map(validated)).collect::<Validated<Graphics, _>>().ok()
}

fn stroked(shape: BezPath, pen: &Pen, linetype: Option<Linetype>) -> Result<Element, DraftingError> {
    Path::try_new(shape).map(|path| Element::Stroke { path, pen: pen.clone(), linetype }).map_err(|error| LineworkError::from(error).into())
}

fn filled(shape: impl Shape, fill_rule: FillRule, color: Color, opacity: NormalizedF64, tolerance: StrictlyPositiveFinite) -> Result<Element, DraftingError> {
    Region::new(shape, fill_rule, tolerance).map(|region| Element::Fill { region, color, opacity }).map_err(DraftingError::from)
}

fn colored(color: AlphaColor<Srgb>) -> Result<(Color, NormalizedF64), DraftingError> {
    let (opaque, alpha) = color.split();
    NormalizedF64::new(f64::from(alpha)).map(|opacity| (Color::Srgb(opaque), opacity)).ok_or(DraftingError::Unsupported(Feature::Opacity))
}

fn terminated(terminator: &Terminator, head: Head, tip: Point, toward: Vec2, tolerance: StrictlyPositiveFinite) -> Result<Element, DraftingError> {
    (toward.is_finite() && toward != Vec2::ZERO).ok_or(DraftingError::Geometry(Geometry::Coincident))?;
    let basis = oriented(tip, toward);
    let Terminator { size, pen, .. } = terminator;
    let length = size.get();
    let accuracy = tolerance.get();
    let solid = |shape: BezPath| filled(basis * shape, FillRule::NonZero, pen.color.clone(), pen.opacity, tolerance);
    let outlined = |shape: BezPath| stroked(basis * shape, pen, None);
    let disc = || Circle::new(Point::ORIGIN, length * 0.5).to_path(accuracy);
    match head {
        Head::Arrow { angle, arrowhead } => {
            let spread = length * (angle.into_inner().get::<radian>() * 0.5).tan();
            let [left, right] = [Point::new(-length, spread), Point::new(-length, -spread)];
            match arrowhead {
                Arrowhead::Filled => solid(Triangle::new(Point::ORIGIN, left, right).to_path(accuracy)),
                Arrowhead::Closed => outlined(Triangle::new(Point::ORIGIN, left, right).to_path(accuracy)),
                Arrowhead::Open => outlined(polyline([left, Point::ORIGIN, right])),
            }
        }
        Head::Oblique => {
            let reach = length * 0.5 * FRAC_1_SQRT_2;
            outlined(Line::new((-reach, reach), (reach, -reach)).to_path(accuracy))
        }
        Head::Dot => solid(disc()),
        Head::Origin => outlined(disc()),
        Head::Datum => {
            let half = length / 3.0_f64.sqrt();
            solid(Triangle::new((0.0, half), (0.0, -half), (-length, 0.0)).to_path(accuracy))
        }
    }
}

fn tangent(segment: PathSeg, parameter: f64) -> Option<Vec2> {
    let vector = match segment {
        PathSeg::Line(line) => line.p1 - line.p0,
        PathSeg::Quad(_) | PathSeg::Cubic(_) => {
            let first = segment.to_cubic().deriv();
            let second = first.deriv();
            let side = match parameter {
                1.0.. => -1.0,
                _ => 1.0,
            };
            [first.eval(parameter).to_vec2(), second.eval(parameter).to_vec2() * side, (second.p1 - second.p0)].into_iter().find(|&direction| direction != Vec2::ZERO)?
        }
    };
    let unit = vector.normalize();
    unit.is_finite().then_some(unit)
}

fn measured(segments: impl IntoIterator<Item = PathSeg>, accuracy: f64) -> Vec<(PathSeg, f64, f64)> {
    segments
        .into_iter()
        .scan(0.0, |total: &mut f64, segment| {
            let from = *total;
            *total += segment.arclen(accuracy);
            Some((segment, from, *total))
        })
        .collect()
}

fn station(measured: &[(PathSeg, f64, f64)], at: f64, accuracy: f64) -> Option<(PathSeg, f64)> {
    measured.get(measured.partition_point(|&(_, _, to)| to < at)).filter(|_| at >= 0.0).map(|&(segment, from, to)| (segment, segment.inv_arclen((at - from).min(to - from), accuracy)))
}

fn tipped(terminator: &Terminator, head: Head, segments: impl IntoIterator<Item = PathSeg>, tolerance: StrictlyPositiveFinite) -> Result<Element, DraftingError> {
    let accuracy = tolerance.get();
    let measured = measured(segments, accuracy);
    let length = measured.last().map_or_default(|&(_, _, to)| to);
    let [tip, base] = [0.0, terminator.size.get().max(accuracy).min(length)].map(|at| station(&measured, at, accuracy).map(|(segment, parameter)| segment.eval(parameter)));
    let (tip, base) = tip.zip(base).ok_or(DraftingError::Geometry(Geometry::Coincident))?;
    terminated(terminator, head, tip, tip - base, tolerance)
}

fn transformed(graphics: Graphics, affine: Affine) -> Result<Graphics, NEVec<DraftingError>> {
    let Graphics { elements, masks } = graphics;
    let placement = Placement::try_new(affine).map_err(DraftingError::from)?;
    validated(transform(elements, placement).map_err(DraftingError::linework))
        .map2(masks.iter().map(|mask| mask.transform(placement).map_err(DraftingError::from)).collect::<Validated<Vec<_>, _>>(), |elements, masks| Graphics { elements, masks })
        .ok()
}

#[must_use]
pub fn bounds(graphics: &Graphics, frame: Affine) -> Rect {
    graphics
        .masks
        .iter()
        .map(|mask| mask.path_segments(0.0).map(|segment| (frame * segment).bounding_box()).reduce(|left, right| left.union(right)).unwrap_or_default())
        .reduce(|left, right| left.union(right))
        .unwrap_or_default()
}

fn graduated<I, T>(typesetter: &mut Typesetter, style: &Style, basis: Affine, size: Size, ticks: I, (direction, anchor, baseline): (Vec2, Anchor, Baseline)) -> Result<Graphics, NEVec<DraftingError>>
where
    I: IntoIterator<Item = (f64, Option<T>)>,
    T: fmt::Display,
{
    let accuracy = style.tolerance.get();
    let gap = style.gap.get();
    let Size { width: length, height: thickness } = size;
    let ticks = ticks.into_iter().collect::<Vec<_>>();
    let outline = iter::chain(
        Rect::new(0.0, 0.0, length, thickness).path_elements(accuracy),
        ticks.iter().flat_map(|&(position, _)| Line::new((position, thickness), (position, thickness + gap)).path_elements(accuracy)),
    )
    .collect::<BezPath>();
    let labels = ticks
        .into_iter()
        .filter_map(|(position, content)| {
            content.map(|content| {
                text::labelled(typesetter, style, &Label { content: content.to_string().into(), .. }, basis * Point::new(position, gap.mul_add(2.0, thickness)), direction, anchor, baseline)
            })
        })
        .map(validated)
        .collect::<Validated<Graphics, _>>();
    let bar = Region::new(basis * Rect::new(0.0, 0.0, length, thickness + gap).to_path(accuracy), FillRule::NonZero, style.tolerance).map_err(DraftingError::from);
    Validated::from(stroked(basis * outline, &style.pen, None))
        .map3(Validated::from(bar), labels, |stroke, bar, texts| [Graphics { elements: vec![stroke], masks: vec![bar] }, texts].into_iter().collect())
        .ok()
}

fn directed(affine: Affine, direction: Vec2) -> Vec2 { (affine.with_translation(Vec2::ZERO) * direction.to_point()).to_vec2() }

fn located(placement: Placement, at: Point, angle: Angle) -> (Point, Vec2) { (*placement * at, directed(*placement, Vec2::from_angle(angle.get::<radian>()))) }

fn oriented(origin: Point, direction: Vec2) -> Affine { Affine::rotate(direction.atan2()).then_translate(origin.to_vec2()) }

fn readable(direction: Vec2) -> Vec2 {
    let vertical = direction.x.abs() <= direction.y.abs() * (f64::EPSILON * 64.0);
    match direction {
        Vec2 { y, .. } if vertical && y <= 0.0 => direction,
        Vec2 { x, .. } if !vertical && x > 0.0 => direction,
        flipped => -flipped,
    }
}

const fn fraction(anchor: Anchor) -> f64 {
    match anchor {
        Anchor::Start => 0.0,
        Anchor::Middle => 0.5,
        Anchor::End => 1.0,
    }
}

fn polyline(points: impl IntoIterator<Item = Point>) -> BezPath {
    points
        .into_iter()
        .enumerate()
        .map(|(index, point)| match index {
            0 => PathEl::MoveTo(point),
            _ => PathEl::LineTo(point),
        })
        .collect()
}

fn edges(sizes: impl IntoIterator<Item = f64>) -> impl Iterator<Item = f64> {
    iter::once(0.0).chain(sizes.into_iter().scan(0.0, |total: &mut f64, size| {
        *total += size;
        Some(*total)
    }))
}

fn units(length: Length, unit: PositiveLength) -> f64 { (length / *unit).get::<ratio>() }

// --- [COMPOSITION] ---------------------------------------------------------------------

pub mod dimensions;
pub mod leaders;
mod legends;
mod marks;
pub mod notation;
mod sheets;
mod symbols;
mod tables;
mod text;
mod tolerances;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use legends::{Entry, Key, Layout, Legend, Ramp, Swatch};
pub use marks::{Breakline, Mark};
pub use sheets::{Fit, Layer, Mention, Reference, Set, Sheet, Usage, Viewport, compose, raster};
pub use symbols::{Base, Definition, Instance};
pub use tables::{Cell, Column, Rule, Table};
pub use text::{Block, Frame, Label, Note, Output, Typesetter};
pub use tolerances::{Characteristic, Datum, FeatureControl, Modifier, Zone};
