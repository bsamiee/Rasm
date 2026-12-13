#![feature(default_field_values, deref_patterns, iterator_try_collect)]

use std::sync::Arc;

use kurbo::Vec2;
use linebender_resource_handle::{Blob, FontData};
use nonempty_collections::NEVec;
use rasm_drawing::{DashesError, DeflectionError, FamilyError, FontWeightError, Glyph, GlyphRun, LineworkError, MiterLimitError, Placement, PositiveLengthError, ResolutionError, SlantError, Target};
use typed_floats::tf64::StrictlyPositiveFinite;
use typed_floats::{InvalidNumber, as_const};

// --- [CONSTANTS] -----------------------------------------------------------------------

const TOLERANCE: StrictlyPositiveFinite = as_const!(StrictlyPositiveFinite, 1.0e-4);

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    ClippedElements,
    OneConnectedCycle,
    SpacingErrors,
    BoundaryClip,
    TransformedStroke,
    OneTransformedViewportSegment,
    LayerError,
    OneLayerError,
    FirstElementError,
    OverflowError,
    ElementError,
    TransformedElementsInPaintOrder,
    OneTransformedSegment,
    TwoDashLengths,
    StartAlignment,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error(transparent)]
    Linework(#[from] LineworkError),
    #[error("multiple linework errors: {0:?}")]
    Lineworks(NEVec<LineworkError>),
    #[error(transparent)]
    Sweep(#[from] linesweeper::Error),
    #[error(transparent)]
    Float(#[from] InvalidNumber),
    #[error(transparent)]
    Dashes(#[from] DashesError),
    #[error(transparent)]
    Deflection(#[from] DeflectionError),
    #[error(transparent)]
    Family(#[from] FamilyError),
    #[error(transparent)]
    FontWeight(#[from] FontWeightError),
    #[error(transparent)]
    MiterLimit(#[from] MiterLimitError),
    #[error(transparent)]
    PositiveLength(#[from] PositiveLengthError),
    #[error(transparent)]
    Resolution(#[from] ResolutionError),
    #[error(transparent)]
    Slant(#[from] SlantError),
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

impl From<NEVec<LineworkError>> for Failure {
    fn from(value: NEVec<LineworkError>) -> Self { Self::Lineworks(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn sample_glyph_run(target: Target, placement: Placement) -> GlyphRun {
    GlyphRun {
        font: FontData::new(Blob::from(Vec::new()), 0),
        family: Arc::from("fixture"),
        size: as_const!(StrictlyPositiveFinite, 3.5),
        variations: Arc::from([]),
        glyphs: vec![Glyph { id: 17, cluster: (0..1).into(), advance: Vec2::new(2.0, 0.0), offset: Vec2::ZERO }],
        text: Arc::from("A"),
        placement,
        target,
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod cleanup;
mod hatches;
mod pages;
mod primitives;
mod regions;
mod strokes;
