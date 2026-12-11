#![feature(default_field_values, deref_patterns)]

use itertools::Itertools as _;
use nalgebra::{Point3, Vector3};
use nonempty_collections::NEVec;
use proptest::collection::vec;
use proptest::strategy::Strategy;
use rasm_form_finding::{FormError, Node};
use rasm_stats::BoundsError;
use typed_floats::InvalidNumber;

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct GroundedNet {
    nodes: Vec<Node>,
    edges: Vec<[usize; 2]>,
    densities: Vec<f64>,
}

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum Missing {
    GroupedOptimum,
    CollapsedEdgeOptimum,
    FloatingNodeErrors,
    FirstStart,
    SecondStart,
}

// --- [ERRORS] --------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error("form finding failed with {0:?}")]
    Form(NEVec<FormError>),
    #[error(transparent)]
    Float(#[from] InvalidNumber),
    #[error(transparent)]
    Bounds(#[from] BoundsError),
    #[error("missing expected {0:?}")]
    Missing(Missing),
}

impl From<NEVec<FormError>> for Failure {
    fn from(value: NEVec<FormError>) -> Self { Self::Form(value) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

fn grounded_network() -> impl Strategy<Value = GroundedNet> {
    (2_usize..=4, 1_usize..=4).prop_flat_map(|(supports, free)| {
        let total = supports + free;
        (
            vec((-4.0_f64..4.0, -4.0_f64..4.0, -4.0_f64..4.0), supports),
            vec(((-4.0_f64..4.0, -4.0_f64..4.0, -4.0_f64..4.0), (-3.0_f64..3.0, -3.0_f64..3.0, -3.0_f64..3.0)), free),
            vec((0_usize..total, 0_usize..total), 0..=4),
            vec(0.5_f64..8.0, free + 5),
        )
            .prop_map(move |(anchors, moving, extra, densities)| {
                let nodes = anchors
                    .into_iter()
                    .map(|(x, y, z)| Node::Support(Point3::new(x, y, z)))
                    .interleave(moving.into_iter().map(|((x, y, z), (fx, fy, fz))| Node::Free { position: Point3::new(x, y, z), load: Vector3::new(fx, fy, fz) }))
                    .collect::<Vec<_>>();
                let (held, movable): (Vec<_>, Vec<_>) = (0..total).partition(|&index| matches!(nodes[index], Node::Support(_)));
                let edges = core::iter::once([held[0], movable[0]])
                    .chain(movable.iter().tuple_windows().map(|(&first, &second)| [second, first]))
                    .chain(core::iter::once([movable[movable.len() - 1], held[1]]))
                    .chain(extra.into_iter().filter(|(first, second)| first != second).map(<[usize; 2]>::from))
                    .unique_by(|&[first, second]| [first.min(second), first.max(second)])
                    .collect::<Vec<_>>();
                let densities = densities.into_iter().take(edges.len()).collect();
                GroundedNet { nodes, edges, densities }
            })
    })
}

// --- [COMPOSITION] ---------------------------------------------------------------------

mod fdm;
mod inverse;
mod relaxation;
mod validation;
