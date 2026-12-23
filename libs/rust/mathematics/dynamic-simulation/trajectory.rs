use core::iter;

use nalgebra::DMatrix;
use nonempty_collections::NEVec;
use uom::si::f64::Time;

use crate::DynamicsError;

// --- [TYPES] ---------------------------------------------------------------------------

#[nutype::nutype(
    validate(
        with = |instants: &NEVec<Time>| -> Result<(), DynamicsError> {
            let first = *instants.first();
            NEVec::try_from_vec(
                iter::chain(
                    (!first.is_finite()).then_some((0, first)),
                    iter::zip(1.., instants.as_ref().array_windows()).filter(|&(_, [earlier, instant])| !instant.is_finite() || instant <= earlier).map(|(index, &[_, instant])| (index, instant)),
                )
                .collect(),
            )
            .map_or(Ok(()), |instants| Err(DynamicsError::Instants { instants }))
        },
        error = DynamicsError
    ),
    derive(Debug, Clone, PartialEq, Deref)
)]
pub struct Grid(NEVec<Time>);

#[cfg(feature = "ode")]
impl Grid {
    pub(crate) fn through(&self, end: Time) -> &[Time] {
        let instants: &[Time] = self.as_ref();
        &instants[..instants.partition_point(|&instant| instant <= end)]
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Stop {
    Root { function: usize },
    Request { subsystem: usize, time: Time },
    Cancelled,
}

#[derive(Debug, Clone)]
pub struct Trajectory {
    pub mut(crate) times: Vec<Time>,
    pub mut(crate) values: DMatrix<f64>,
    pub mut(crate) stop: Option<Stop>,
}
