use core::num::NonZero;
use core::ops::ControlFlow;

use itertools::Itertools as _;
use nalgebra::Vector3;
use nonempty_collections::NEVec;
use typed_floats::tf64::StrictlyPositiveFinite;

use crate::network::norm;
use crate::{Form, FormError, Input, Network};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Response {
    Bar,
    Cable,
    Strut,
}

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Member {
    pub stiffness: f64,
    pub rest: f64,
    pub response: Response,
}

impl Response {
    const fn project(self, axial: f64) -> f64 {
        match self {
            Self::Bar => axial,
            Self::Cable => axial.max(0.0),
            Self::Strut => axial.min(0.0),
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn equilibrium(network: &Network, members: &[Member], tolerance: StrictlyPositiveFinite, steps: NonZero<u32>) -> Result<Form, NEVec<FormError>> {
    let invalid = members.iter().positions(|&Member { stiffness, rest, .. }| !(stiffness.is_finite() && stiffness > 0.0 && rest.is_finite() && rest >= 0.0));
    network.edge_input(Input::Members, members.len(), invalid)?;
    let moving = || network.ranks.iter().positions(Option::is_some);
    let observe = |form: &mut Form, mass: &mut [f64], step| {
        mass.fill(0.0);
        network.balance(form, |edge, span, length| {
            let Member { stiffness, rest, response } = members[edge];
            let stretch = response.project(length - rest);
            let force = stiffness * stretch;
            let density = match (length, rest) {
                (_, 0.0) => response.project(stiffness),
                (0.0, _) => 0.0,
                _ => force / length,
            };
            let pull = match stretch {
                0.0 => Vector3::zeros(),
                _ => (span / length) * force,
            };
            network.edges[edge].into_iter().for_each(|node| mass[node] += stiffness + density.abs());
            (force, pull)
        });
        let finite = form.forces.iter().chain(form.lengths.iter()).chain(form.reactions.iter().flatten()).all(|value| value.is_finite());
        let peak = moving().map(|node| norm(form.reactions[node])).fold(0.0_f64, f64::max);
        match peak {
            _ if !finite || !peak.is_finite() => ControlFlow::Break(Err(FormError::Diverged { step })),
            peak if peak <= tolerance.get() => ControlFlow::Break(Ok(())),
            peak => ControlFlow::Continue(peak),
        }
    };
    let mut form = Form::new(network.positions(), members.len());
    let mut velocity = vec![Vector3::zeros(); network.nodes.len()];
    let mut mass = vec![0.0; network.nodes.len()];
    let outcome = try bikeshed ControlFlow<Result<(), FormError>, Result<(), FormError>> {
        (0..steps.get()).try_fold(0.0, |previous, step| {
            observe(&mut form, &mut mass, step)?;
            let gain = match previous {
                0.0 => 0.5,
                _ => 1.0,
            };
            let energy = moving()
                .map(|node| {
                    velocity[node] -= gain * (form.reactions[node] / mass[node]);
                    norm(velocity[node] * mass[node].sqrt())
                })
                .fold(0.0, f64::hypot);
            match energy {
                falling if falling < previous => {
                    moving().for_each(|node| {
                        form.positions[node] -= 0.5 * (velocity[node] + form.reactions[node] / mass[node]);
                        velocity[node] = Vector3::zeros();
                    });
                    ControlFlow::Continue(0.0)
                }
                rising if rising.is_finite() => {
                    moving().for_each(|node| form.positions[node] += velocity[node]);
                    ControlFlow::Continue(rising)
                }
                _ => ControlFlow::Break(Err(FormError::Diverged { step })),
            }
        })?;
        Err(FormError::Unconverged { steps, residual: observe(&mut form, &mut mass, steps.get())? })
    };
    outcome.into_value()?;
    Ok(form)
}
