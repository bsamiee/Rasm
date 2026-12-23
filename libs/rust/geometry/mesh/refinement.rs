use core::f64::consts::FRAC_PI_3;
use std::borrow::Cow;

use bounded_integer::BoundedU16;
use manifold_rust::cancel::CancelToken;
use strict_num::NormalizedF64;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::ConstZero as _;
use uom::si::angle::degree;
use uom::si::f64::Angle;

use crate::{MeshError, Operation, Solid};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Refinement {
    Divisions(BoundedU16<2, { u16::MAX }>, Option<Smoothing>),
    Length(StrictlyPositiveFinite, Option<Smoothing>),
    Tolerance(StrictlyPositiveFinite, Smoothing),
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Smoothing {
    pub sharp_angle: Angle = Angle { value: FRAC_PI_3, ..Angle::ZERO },
    pub min_smoothness: NormalizedF64 = NormalizedF64::ZERO,
}

impl Smoothing {
    #[must_use]
    pub fn apply(self, solid: &Solid) -> Solid { Solid(solid.0.smooth_out(self.sharp_angle.get::<degree>(), self.min_smoothness.get())) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn refine(solid: &Solid, refinement: Refinement, token: Option<&CancelToken>) -> Result<Option<Solid>, MeshError> {
    let smoothed = |smoothing: Option<Smoothing>| smoothing.map_or(Cow::Borrowed(solid), |smoothing| Cow::Owned(smoothing.apply(solid)));
    Solid::checked(
        Operation::Refine,
        match refinement {
            Refinement::Divisions(count, smoothing) => smoothed(smoothing).0.refine(i32::from(count.get())),
            Refinement::Length(length, smoothing) => smoothed(smoothing).0.refine_to_length(length.get()),
            Refinement::Tolerance(tolerance, smoothing) => smoothing.apply(solid).0.refine_to_tolerance(tolerance.get()),
        },
        token,
    )
}
