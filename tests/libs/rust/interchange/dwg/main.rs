#![feature(default_field_values, deref_patterns)]

use std::sync::Arc;

use acadrust::{CadDocument, DxfVersion};
use kurbo::{BezPath, Rect, Shape as _};
use linesweeper::FillRule;
use nonempty_collections::NEVec;
use rasm_drawing::{Color, Element, FamilyError, FontWeightError, LineworkError, Path, Pen, Placement, PositiveLength, PositiveLengthError, Region, Visibility, Width, WidthError, pages};
use rasm_dwg::linework::{Authoring, Projection};
use rasm_dwg::{CadError, Unit};
use strict_num::NormalizedF64;
use typed_floats::InvalidNumber;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::si::f64::Length;
use uom::si::length::millimeter;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    LastPoint,
    ReparameterizedQuarterCircle,
    FiniteRationalSpline,
    SplineEndpoint,
    VisibleFaceEdges,
    OcsProjectedPath,
    ProjectedSegment,
    EllipticHatchRegion,
    SelectedAuditRefusal,
    OmittedArchitectureRecordRefusal,
    NonZero,
    ViewportBoundary,
    PositiveScale,
    PaperLayout,
    TwoViewports,
    OverriddenStroke,
    ViewportDash,
    OriginalStroke,
    PaperStroke,
    OutsideClipFollowedByUnmaskedStroke,
    ClippedPrecedingStroke,
    PointMarker,
    ModelLayout,
    PlottedStroke,
    SrgbColor,
    TextElement,
    AttachedMtext,
    BackgroundMask,
    Mtext,
    ReflectedText,
    ReloadedText,
    ReloadedMtext,
    RotationOnlyMtext,
    AlignedText,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Cad(#[from] CadError),
    #[error("multiple CAD errors: {0:?}")]
    CadMany(NEVec<CadError>),
    #[error(transparent)]
    Dxf(#[from] acadrust::DxfError),
    #[error(transparent)]
    Linework(#[from] LineworkError),
    #[error(transparent)]
    Length(#[from] PositiveLengthError),
    #[error(transparent)]
    Width(#[from] WidthError),
    #[error(transparent)]
    FontWeight(#[from] FontWeightError),
    #[error(transparent)]
    Family(#[from] FamilyError),
    #[error(transparent)]
    Float(#[from] InvalidNumber),
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

impl From<NEVec<CadError>> for Failure {
    fn from(value: NEVec<CadError>) -> Self { Self::CadMany(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn tol(value: f64) -> Result<StrictlyPositiveFinite, Failure> { Ok(StrictlyPositiveFinite::new(value)?) }

fn projection() -> Result<Projection, Failure> { Ok(Projection { tolerance: tol(1.0e-3)?, .. }) }

fn authoring(unit: Unit) -> Result<Authoring, Failure> { Ok(Authoring { tolerance: tol(1.0e-3)?, unit, version: DxfVersion::AC1032 }) }

fn mm_unit() -> Result<PositiveLength, Failure> { Ok(PositiveLength::try_new(Length::new::<millimeter>(1.0))?) }

fn mm_doc() -> CadDocument {
    let mut doc = CadDocument::with_version(DxfVersion::AC1032);
    doc.header.insertion_units = Unit::Millimeters as i16;
    doc.header.measurement = 1;
    doc
}

fn srgb_pen(r: u8, g: u8, b: u8, width: f64) -> Result<Pen, Failure> {
    Ok(Pen { width: Width::try_new(width)?, color: Color::Srgb(color::OpaqueColor::from_rgb8(r, g, b)), opacity: NormalizedF64::ONE, .. })
}

fn rect_region(x0: f64, y0: f64, x1: f64, y1: f64) -> Result<Region, Failure> { Ok(Region::new(Rect::new(x0, y0, x1, y1).to_path(0.0), FillRule::NonZero, tol(1.0e-3)?)?) }

fn stroke_line(x0: f64, y0: f64, x1: f64, y1: f64) -> Result<Element, Failure> {
    let mut path = BezPath::new();
    path.move_to((x0, y0));
    path.line_to((x1, y1));
    Ok(Element::Stroke { path: Path::try_new(path).map_err(LineworkError::from)?, pen: srgb_pen(0, 0, 0, 0.25)?, linetype: None })
}

fn visible_layer(name: &str, elements: Vec<Element>) -> pages::Layer { pages::Layer { name: Arc::from(name), print: Visibility::Visible, view: Visibility::Visible, elements } }

fn placement(affine: kurbo::Affine) -> Result<Placement, Failure> { Ok(Placement::try_new(affine)?) }

// --- [COMPOSITION] ---------------------------------------------------------------------

mod curves;
mod io;
mod layouts;
mod linework;
mod text;
mod units;
