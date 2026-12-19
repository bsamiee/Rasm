#![feature(cmp_minmax, const_result_trait_fn, const_trait_impl, default_field_values, deref_patterns, float_conversions, impl_trait_in_assoc_type, mut_restriction)]
#![cfg_attr(feature = "views", feature(integer_casts, once_cell_try))]

use std::sync::Arc;

use color::{OpaqueColor, Srgb};
use itertools::Itertools as _;
use kurbo::{Affine, BezPath, PathSeg, Vec2};
use linesweeper::Error;
use nonempty_collections::{IntoNonEmptyIterator as _, NEVec, NonEmptyIterator as _};
use stacksafe::StackSafe;
use strict_num::NormalizedF64;
use uom::ConstZero as _;
use uom::si::angle::radian;
use uom::si::f64::{Angle, Length, LinearNumberDensity};

use crate::hatches::Pattern;
use crate::regions::Region;
use crate::strokes::{Dash, Linetype, Pen};
use crate::text::{GlyphRun, Text};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Side {
    Inside,
    Outside,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Target {
    Model,
    Drafting,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, enum_map::Enum)]
pub enum Visibility {
    Visible,
    Hidden,
}

// --- [MODELS] --------------------------------------------------------------------------

#[nutype::nutype(validate(predicate = |length: &Length| length.is_normal() && length.is_sign_positive()), derive(Debug, Clone, Copy, PartialEq, PartialOrd, Deref))]
pub struct PositiveLength(Length);

#[nutype::nutype(validate(predicate = |density: &LinearNumberDensity| density.is_normal() && density.is_sign_positive()), derive(Debug, Clone, Copy, PartialEq, Deref))]
pub struct Resolution(LinearNumberDensity);

#[nutype::nutype(validate(predicate = |angle: &Angle| (Angle::ZERO..=Angle::HALF_TURN).contains(angle)), derive(Debug, Clone, Copy, PartialEq, PartialOrd))]
pub struct Deflection(Angle);

#[nutype::nutype(validate(with = invertible, error = LineworkError), default = Affine::IDENTITY, derive(Debug, Clone, Copy, PartialEq, Deref, Default))]
pub struct Placement(Affine);

#[nutype::nutype(validate(with = finite, error = Error), derive(Debug, Clone, PartialEq, Deref))]
pub struct Path(BezPath);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Cmyk {
    pub cyan: u8,
    pub magenta: u8,
    pub yellow: u8,
    pub black: u8,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Color {
    Srgb(OpaqueColor<Srgb>),
    Cmyk(Cmyk),
    Spot { name: Arc<str>, tint: u8, alternate: Cmyk },
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum Content {
    Svg(Arc<[u8]>),
    Raster(Arc<[u8]>),
    Pdf { bytes: Arc<[u8]>, page: usize },
}

#[derive(Debug, Clone, PartialEq)]
pub enum Element {
    Stroke {
        path: Path,
        pen: Pen,
        linetype: Option<Linetype>,
    },
    Fill {
        region: Region,
        color: Color,
        opacity: NormalizedF64 = NormalizedF64::ONE,
    },
    Hatch {
        region: Region,
        pattern: Pattern,
        placement: Placement,
        pen: Pen,
    },
    Text {
        text: Text,
        color: Color,
        opacity: NormalizedF64 = NormalizedF64::ONE,
    },
    Glyphs {
        run: GlyphRun,
        color: Color,
        opacity: NormalizedF64 = NormalizedF64::ONE,
    },
    Placed {
        content: Content,
        placement: Placement,
        opacity: NormalizedF64 = NormalizedF64::ONE,
    },
    Clip {
        region: Region,
        keep: Side,
        elements: StackSafe<Vec<Self>>,
    },
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum LineworkError {
    #[error(transparent)]
    Sweep(#[from] Error),
    #[error("affine [{}] is singular or not finite", .0.as_coeffs().iter().format(", "))]
    Placement(Affine),
    #[error("{0} leaves its range once scaled")]
    Scaled(Dash),
    #[error("hatch family {family} places its rows {spacing} apart on paper, under the tolerance")]
    Spacing { family: usize, spacing: f64 },
    #[error("element {index}: {}", errors.iter().format("; "))]
    Element { index: usize, errors: NEVec<StackSafe<Self>> },
    #[error("layer {name}: {}", errors.iter().format("; "))]
    Layer { name: Arc<str>, errors: NEVec<StackSafe<Self>> },
}

impl LineworkError {
    fn element(index: usize) -> impl FnOnce(NEVec<Self>) -> Self { move |errors| Self::Element { index, errors: errors.into_nonempty_iter().map(StackSafe::new).collect() } }
}

impl From<LineworkError> for NEVec<LineworkError> {
    fn from(value: LineworkError) -> Self { Self::new(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn invertible(affine: &Affine) -> Result<(), LineworkError> { (affine.is_finite() && affine.determinant().is_normal() && affine.inverse().is_finite()).ok_or(LineworkError::Placement(*affine)) }

fn finite(path: &BezPath) -> Result<(), Error> {
    match path {
        path if path.is_finite() => Ok(()),
        path if path.is_nan() => Err(Error::NaN),
        _ => Err(Error::Infinity),
    }
}

fn tangents(segment: &PathSeg) -> Option<(Vec2, Vec2)> {
    let mut edges = match *segment {
        PathSeg::Line(line) => [line.p1 - line.p0, Vec2::ZERO, Vec2::ZERO],
        PathSeg::Quad(quad) => [quad.p1 - quad.p0, quad.p2 - quad.p1, Vec2::ZERO],
        PathSeg::Cubic(cubic) => [cubic.p1 - cubic.p0, cubic.p2 - cubic.p1, cubic.p3 - cubic.p2],
    }
    .into_iter()
    .filter(|&edge| edge != Vec2::ZERO);
    let first = edges.next()?;
    let normalized = |edge: Vec2| {
        let magnitude = edge.x.abs().max(edge.y.abs());
        Vec2::new(edge.x / magnitude, edge.y / magnitude)
    };
    Some((normalized(first), normalized(edges.next_back().unwrap_or(first))))
}

fn deflection(incoming: Vec2, outgoing: Vec2) -> Angle { Angle::new::<radian>(incoming.cross(outgoing).atan2(incoming.dot(outgoing)).abs()) }

// --- [COMPOSITION] ---------------------------------------------------------------------

pub mod cleanup;
mod coordinates;
pub mod hatches;
pub mod pages;
pub mod regions;
pub mod strokes;
pub mod text;
#[cfg(feature = "views")]
pub mod views;

// --- [EXPORTS] -------------------------------------------------------------------------

pub use coordinates::{rebase, transform};
