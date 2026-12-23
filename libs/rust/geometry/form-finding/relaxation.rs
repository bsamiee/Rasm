use core::iter;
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

impl Response {
    const fn project(self, axial: f64) -> f64 {
        match self {
            Self::Bar => axial,
            Self::Cable => axial.max(0.0),
            Self::Strut => axial.min(0.0),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Member {
    pub stiffness: f64,
    pub rest: f64,
    pub response: Response,
}

impl Member {
    fn resolve(self, span: Vector3<f64>, length: f64) -> (f64, Vector3<f64>, f64) {
        let Self { stiffness, rest, response } = self;
        let stretch = response.project(length - rest);
        let force = stiffness * stretch;
        let density = match (rest, length) {
            (0.0, _) => response.project(stiffness),
            (_, 0.0) => 0.0,
            _ => force / length,
        };
        let pull = match (rest, stretch) {
            (_, 0.0) => Vector3::zeros(),
            (0.0, _) => span * density,
            _ => (span / length) * force,
        };
        (force, pull, stiffness + density.abs())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn equilibrium(network: &Network, members: &[Member], tolerance: StrictlyPositiveFinite, steps: NonZero<u32>) -> Result<Form, NEVec<FormError>> {
    let invalid = members.iter().positions(|&Member { stiffness, rest, .. }| !(stiffness.is_finite() && stiffness > 0.0 && rest.is_finite() && rest >= 0.0));
    network.edge_input(Input::Members, members.len(), invalid)?;

    let mut form = Form::new(network.positions(), members.len());
    let mut motion = vec![(Vector3::zeros(), 0.0); network.free.len()];
    let outcome = (0..steps.get()).try_fold(0.0, |previous, step| match observe(network, members, &mut form, &mut motion, step) {
        Err(error) => ControlFlow::Break(Err(error)),
        Ok(peak) if peak <= tolerance.get() => ControlFlow::Break(Ok(())),
        Ok(_) => advance(&network.free, &mut form, &mut motion, previous, step),
    });

    match outcome {
        ControlFlow::Break(result) => result,
        ControlFlow::Continue(_) => observe(network, members, &mut form, &mut motion, steps.get()).and_then(|residual| (residual <= tolerance.get()).ok_or(FormError::Unconverged { steps, residual })),
    }?;
    Ok(form)
}

fn observe(network: &Network, members: &[Member], form: &mut Form, motion: &mut [(Vector3<f64>, f64)], step: u32) -> Result<f64, FormError> {
    motion.iter_mut().for_each(|(_, mass)| *mass = 0.0);
    network.balance(form, |edge, ends, span, length| {
        let (force, pull, mass) = members[edge].resolve(span, length);
        ends.into_iter().filter_map(|node| network.rank(node)).for_each(|row| motion[row].1 += mass);
        (force, pull)
    });
    let finite = form.forces.iter().chain(form.lengths.iter()).chain(form.reactions.iter().flatten()).all(|value| value.is_finite());
    let peak = network.free.iter().map(|&node| norm(form.reactions[node])).fold(0.0_f64, f64::max);
    (finite && peak.is_finite()).then_some(peak).ok_or(FormError::Diverged { step })
}

fn advance(free: &[usize], form: &mut Form, motion: &mut [(Vector3<f64>, f64)], previous: f64, step: u32) -> ControlFlow<Result<(), FormError>, f64> {
    let gain = match previous {
        0.0 => 0.5,
        _ => 1.0,
    };
    let trial = iter::zip(free, motion.iter_mut())
        .map(|(&node, (velocity, mass))| {
            *velocity -= gain * (form.reactions[node] / *mass);
            norm(*velocity * mass.sqrt())
        })
        .fold(0.0, f64::hypot);
    match trial {
        falling if falling < previous => {
            iter::zip(free, motion).for_each(|(&node, (velocity, mass))| {
                form.positions[node] -= *velocity * 0.5 + (form.reactions[node] / *mass) * 0.5;
                *velocity = Vector3::zeros();
            });
            ControlFlow::Continue(0.0)
        }
        rising if rising.is_finite() => {
            iter::zip(free, motion.iter()).for_each(|(&node, (velocity, _))| form.positions[node] += velocity);
            ControlFlow::Continue(rising)
        }
        _ => ControlFlow::Break(Err(FormError::Diverged { step })),
    }
}
