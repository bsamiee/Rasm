#![feature(const_result_trait_fn, const_trait_impl, default_field_values, deref_patterns, iter_next_chunk)]

use core::fmt::Debug;
use core::panic::Location;
use std::assert_matches;
use std::sync::Arc;

use acadrust::objects::{Layout, ObjectType};
use acadrust::{CadDocument, DxfVersion, EntityType, Handle};
use kurbo::{BezPath, Line, Rect, Shape as _};
use linesweeper::FillRule;
use nonempty_collections::NEVec;
use rasm_drawing::hatches::FamilyError;
use rasm_drawing::regions::Region;
use rasm_drawing::strokes::Pen;
use rasm_drawing::text::FontWeightError;
use rasm_drawing::{Color, Element, LineworkError, Path, PositiveLength, PositiveLengthError, pages};
use rasm_dwg::{Authoring, CadError, Projection, Refusal, Unit};
use typed_floats::as_const;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use uom::si::f64::Length;
use uom::si::length::millimeter;

// --- [MODULES] -------------------------------------------------------------------------

mod curves;
mod io;
mod layouts;
mod linework;
mod text;
mod units;

// --- [VALUES] --------------------------------------------------------------------------

const TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 1.0e-3);
const AUTHORING: Authoring = Authoring { tolerance: TOLERANCE, .. };
const PROJECTION: Projection = Projection { tolerance: TOLERANCE, .. };

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, derive_more::Display, derive_more::Error, derive_more::From)]
enum Failure {
    Cad(CadError),
    #[display("multiple CAD errors: {_0:?}")]
    CadMany(#[error(not(source))] NEVec<CadError>),
    Dxf(acadrust::DxfError),
    Linework(LineworkError),
    Length(PositiveLengthError),
    FontWeight(FontWeightError),
    Family(FamilyError),

    #[display("missing expected value at {_0}")]
    Missing(#[error(not(source))] &'static Location<'static>),
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn projected_elements(doc: &mut CadDocument, projection: &Projection) -> Result<impl Iterator<Item = Element> + use<>, Failure> {
    Ok(projection.layers(doc)?.1.into_iter().flat_map(|layer| layer.elements))
}

fn strokes(doc: &mut CadDocument, projection: &Projection) -> Result<impl Iterator<Item = (BezPath, Pen)> + use<>, Failure> {
    Ok(projected_elements(doc, projection)?.filter_map(|element| match element {
        Element::Stroke { path, pen, .. } => Some((path.into_inner(), pen)),
        Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
    }))
}

fn layout_for_block(doc: &mut CadDocument, block: Handle) -> Option<&mut Layout> {
    doc.objects.values_mut().find_map(|object| match object {
        ObjectType::Layout(layout) if layout.block_record == block => Some(layout.as_mut()),
        _ => None,
    })
}

// --- [FIXTURES] ------------------------------------------------------------------------

fn drawing(entity: EntityType) -> Result<CadDocument, Failure> {
    let mut doc = mm_doc();
    doc.add_entity(entity)?;
    Ok(doc)
}

fn mm_doc() -> CadDocument {
    let mut doc = CadDocument::with_version(DxfVersion::AC1032);
    doc.header.insertion_units = Unit::Millimeters as i16;
    doc.header.measurement = Unit::Millimeters.measurement() as i16;
    doc
}

fn mm_unit() -> Result<PositiveLength, Failure> { Ok(PositiveLength::try_new(Length::new::<millimeter>(1.0))?) }
fn rect_region(x0: f64, y0: f64, x1: f64, y1: f64) -> Result<Region, Failure> { Ok(Region::new(Rect::new(x0, y0, x1, y1), FillRule::NonZero, TOLERANCE)?) }
fn srgb_pen(r: u8, g: u8, b: u8, width: PositiveFinite) -> Pen { Pen { width, color: Color::Srgb(color::OpaqueColor::from_rgb8(r, g, b)), .. } }
fn visible_layer(name: &str, elements: Vec<Element>) -> pages::Layer { pages::Layer { name: Arc::from(name), elements, .. } }

fn stroke_line(x0: f64, y0: f64, x1: f64, y1: f64) -> Result<Element, Failure> {
    Ok(Element::Stroke { path: Path::try_new(Line::new((x0, y0), (x1, y1)).to_path(0.0)).map_err(LineworkError::from)?, pen: srgb_pen(0, 0, 0, as_const!(PositiveFinite, 0.25)), linetype: None })
}

#[track_caller]
fn assert_refused(result: Result<impl Debug, NEVec<CadError>>, expected: Refusal) {
    assert_matches!(result, Err(errors) if matches!(errors.first(), CadError::Refused { reason, .. } if *reason == expected), "expected refusal {expected:?}");
}

#[track_caller]
fn exact_count<T, const N: usize>(mut elements: impl Iterator<Item = T>) -> Result<[T; N], Failure> {
    let location = Location::caller();
    let items = elements.next_chunk().map_err(|_| Failure::Missing(location))?;
    elements.next().is_none().then_some(items).ok_or(Failure::Missing(location))
}
