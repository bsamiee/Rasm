#![feature(default_field_values, deref_patterns, iterator_try_collect)]

use std::sync::Arc;

use color::{OpaqueColor, Srgb};
use linebender_resource_handle::Blob;
use nonempty_collections::NEVec;
use parlance::{FontFamily, GenericFamily};
use rasm_drafting::notation::{Decimal, Increment, Subdivision};
use rasm_drafting::{Arrowhead, DraftingError, Head, IncludedAngle, IncludedAngleError, Lettering, Style, Terminator, Typesetter, leaders};
use rasm_drawing::{Color, Element, GlyphRun, LineworkError, Path, Pen, PositiveLength, PositiveLengthError, Region, ResolutionError};
use rust_decimal::Decimal as Dec;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use typed_floats::{InvalidNumber, as_const};
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length};
use uom::si::length::millimeter;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    CrossSheetLink,
    DimensionExtension,
    DimensionSpan,
    DotTerminator,
    FontMetric,
    FrameStrokes,
    GlyphCluster,
    GlyphOutline,
    GlyphRun,
    LeaderLanding,
    LeaderStroke,
    LegendGraphics,
    LineBreak,
    MarkGraphics,
    MarkStroke,
    ModelLayer,
    NonZero,
    NotesLayer,
    PlacedRaster,
    Refusal,
    ScaleBarFill,
    Sheet,
    SplineApproach,
    SymbolFill,
    ToleranceLines,
    Viewports,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Drafting(#[from] DraftingError),
    #[error("multiple drafting errors: {0:?}")]
    Draftings(NEVec<DraftingError>),
    #[error(transparent)]
    Linework(#[from] LineworkError),
    #[error("multiple linework errors: {0:?}")]
    Lineworks(NEVec<LineworkError>),
    #[error(transparent)]
    Sweep(#[from] linesweeper::Error),
    #[error(transparent)]
    Float(#[from] InvalidNumber),
    #[error(transparent)]
    FontFace(#[from] ttf_parser::FaceParsingError),
    #[error(transparent)]
    PositiveLength(#[from] PositiveLengthError),
    #[error(transparent)]
    Resolution(#[from] ResolutionError),
    #[error(transparent)]
    IncludedAngle(#[from] IncludedAngleError),
    #[error(transparent)]
    Increment(#[from] rasm_drafting::notation::IncrementError),
    #[error(transparent)]
    Denominator(#[from] rasm_drafting::notation::DenominatorError),
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

impl From<NEVec<DraftingError>> for Failure {
    fn from(value: NEVec<DraftingError>) -> Self { Self::Draftings(value) }
}

impl From<NEVec<LineworkError>> for Failure {
    fn from(value: NEVec<LineworkError>) -> Self { Self::Lineworks(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn stroke_path(element: &Element) -> Option<&Path> {
    match element {
        Element::Stroke { path, .. } => Some(path),
        Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
    }
}

fn fill_region(element: &Element) -> Option<&Region> {
    match element {
        Element::Fill { region, .. } => Some(region),
        Element::Stroke { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Glyphs { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
    }
}

fn glyph_run(element: &Element) -> Option<&GlyphRun> {
    match element {
        Element::Glyphs { run, .. } => Some(run),
        Element::Stroke { .. } | Element::Fill { .. } | Element::Hatch { .. } | Element::Text { .. } | Element::Placed { .. } | Element::Clip { .. } => None,
    }
}

fn test_typesetter() -> Result<Typesetter, Failure> {
    let blobs = typst_kit::fonts::embedded().map(|(font, _)| Blob::new(Arc::new(font.data().as_slice().to_vec())));
    let generics = [(GenericFamily::Serif, Arc::from("Libertinus Serif")), (GenericFamily::SansSerif, Arc::from("Libertinus Serif")), (GenericFamily::Monospace, Arc::from("DejaVu Sans Mono"))];
    Ok(Typesetter::new(blobs, generics, [])?)
}

fn black_pen(width: f64) -> Result<Pen, Failure> { Ok(Pen { width: PositiveFinite::new(width)?, color: Color::Srgb(OpaqueColor::<Srgb>::new([0.0, 0.0, 0.0])), .. }) }

fn default_style() -> Result<Style, Failure> {
    let pen = black_pen(0.25)?;
    let head = Head::Arrow { angle: IncludedAngle::try_new(Angle::new::<degree>(20.0))?, arrowhead: Arrowhead::Filled };
    let terminator = Terminator { size: as_const!(PositiveFinite, 2.5), head, pen: pen.clone() };
    let lettering = Lettering { family: FontFamily::Single(GenericFamily::SansSerif.into()), size: as_const!(StrictlyPositiveFinite, 2.5), color: pen.color.clone(), .. };
    let linear =
        rasm_drafting::notation::Linear::Decimal { unit: rasm_drafting::notation::Unit::<Length>::new::<millimeter>(), decimal: Decimal { increment: Increment::try_new(Dec::new(1, 1))?, .. }, .. };
    let angular = rasm_drafting::notation::Angular::Sexagesimal { subdivision: Subdivision::Minute, decimal: Decimal { increment: Increment::try_new(Dec::ONE)?, .. } };
    Ok(Style {
        pen,
        lettering,
        gap: as_const!(PositiveFinite, 0.75),
        linear,
        angular,
        dimension: rasm_drafting::dimensions::Style { terminator: terminator.clone(), overshoot: as_const!(PositiveFinite, 1.5), .. },
        leader: leaders::Style { terminator: terminator.clone(), landing: as_const!(PositiveFinite, 3.0) },
        arrow: terminator,
        unit: PositiveLength::try_new(Length::new::<millimeter>(1.0))?,
        tolerance: as_const!(StrictlyPositiveFinite, 1.0e-3),
    })
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod annotations;
mod dimensions;
mod notation;
mod sheets;
mod symbols;
mod tables;
mod text;
