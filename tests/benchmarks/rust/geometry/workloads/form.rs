use core::f64::consts::PI;
use core::hint::black_box;
use core::num::NonZero;

use nalgebra::{Point3, Vector3};
use rasm_bench::must;
use rasm_form_finding::relaxation::{Member, Response, equilibrium};
use rasm_form_finding::{Form, Network, Node};
use typed_floats::tf64::StrictlyPositiveFinite;

use super::{AllocationGate, Runner, close, digest};

// --- [CONSTANTS] -----------------------------------------------------------------------

const STIFFNESS: f64 = 10.0;
const REST: f64 = 0.75;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn cable_force(from: Point3<f64>, to: Point3<f64>) -> Vector3<f64> {
    let span = to - from;
    STIFFNESS * (span.norm() - REST).max(0.0) * span.normalize()
}

pub(super) fn register(runner: &mut impl Runner) {
    for (width, height) in [(20_u32, 25_u32), (100, 100)] {
        runner.case(format!("form-finding/relaxation/{}-nodes", width * height), AllocationGate::Balanced, move || {
            let points = (0..width * height)
                .map(|index| {
                    let (x, y) = (index % width, index / width);
                    let anchored = x.is_multiple_of(5) || y.is_multiple_of(5) || x == width - 1 || y == height - 1;
                    let sag = if anchored { 0.0 } else { -0.2 * (PI * f64::from(x % 5) / 5.0).sin() * (PI * f64::from(y % 5) / 5.0).sin() };
                    (Point3::new(f64::from(x), f64::from(y), sag), anchored)
                })
                .collect::<Vec<_>>();
            let edges = (0..width * height)
                .flat_map(|index| {
                    let (x, y) = (index % width, index / width);
                    [(x < width - 1).then_some([index as usize, (index + 1) as usize]), (y < height - 1).then_some([index as usize, (index + width) as usize])].into_iter().flatten()
                })
                .collect::<Vec<_>>();
            let mut loads = vec![Vector3::zeros(); points.len()];
            for &[first, second] in &edges {
                let force = cable_force(points[first].0, points[second].0);
                loads[first] -= force;
                loads[second] += force;
            }
            let nodes = points
                .iter()
                .zip(&loads)
                .map(|(&(position, anchored), &load)| if anchored { Node::Support(position) } else { Node::Free { position: Point3::new(position.x, position.y, 0.0), load } })
                .collect::<Vec<_>>();
            let resultant = points.iter().zip(&loads).filter(|((_, anchored), _)| !anchored).map(|(_, load)| load).sum::<Vector3<f64>>();
            let network = must(Network::new(nodes, edges.clone()).map_err(|errors| errors.first().to_string()));
            let members = vec![Member { stiffness: STIFFNESS, rest: REST, response: Response::Cable }; edges.len()];
            let tolerance = must(StrictlyPositiveFinite::new(1.0e-6));
            let steps = must(NonZero::new(2_000).ok_or("zero relaxation steps"));
            (
                move || must(equilibrium(black_box(&network), black_box(&members), tolerance, steps).map_err(|errors| errors.first().to_string())),
                move |result: &Form| {
                    assert_eq!(result.positions.len(), points.len(), "all cable net nodes returned");
                    assert_eq!(result.forces.len(), edges.len(), "all cable net member forces returned");
                    for (index, (&actual, &(expected, anchored))) in result.positions.iter().zip(&points).enumerate() {
                        close((actual - expected).norm(), 0.0, 2.0e-5);
                        if !anchored {
                            assert!(result.reactions[index].norm() <= tolerance.get(), "free node residual exceeds requested force tolerance");
                        }
                    }
                    for (&[first, second], &force) in edges.iter().zip(result.forces.iter()) {
                        close(force, cable_force(points[first].0, points[second].0).norm(), 1.0e-4);
                    }
                    let reactions = result.reactions.iter().sum::<Vector3<f64>>();
                    close((reactions + resultant).norm(), 0.0, f64::from(width * height) * tolerance.get());
                    digest([u64::from(width * height), edges.len() as u64])
                },
            )
        });
    }
}
