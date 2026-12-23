use core::iter;

use itertools::Itertools as _;
use nalgebra::{Point3, Unit, UnitVector3, Vector2};
use ndarray::{Array, ArrayRef, Dimension, Zip};
use parry3d_f64::bounding_volume::Aabb;
use parry3d_f64::math::Vector;
use parry3d_f64::partitioning::{Bvh, BvhBuildStrategy};
use parry3d_f64::query::{Ray, RayCast as _};
use uom::si::f64::Length;
use uom::si::length::meter;

use super::{Input, finite, refused};
use crate::SiteError;

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Envelope {
    Rights { cap: Option<Length> },
    Collection,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn envelope<D>(kind: Envelope, cells: &ArrayRef<Point3<f64>, D>, edges: &[[Point3<f64>; 2]], suns: &[UnitVector3<f64>]) -> Result<Array<Option<f64>, D>, SiteError>
where D: Dimension {
    let (cap, sign) = match kind {
        Envelope::Rights { cap } => (cap, -1.0),
        Envelope::Collection => (Some(Length::default()), 1.0),
    };
    refused(
        iter::chain(
            cells.iter().positions(|cell| !finite(cell.coords.as_slice())).map(Input::Cell),
            edges.iter().positions(|edge| !edge.iter().all(|point| finite(point.coords.as_slice()))).map(Input::Edge),
        )
        .chain(suns.iter().positions(|sun| !finite(sun.as_slice())).map(Input::Direction))
        .chain(cap.filter(|cap| !cap.is_finite()).map(|_| Input::Cap)),
    )?;

    let directions = suns.iter().filter(|sun| sun.z > 0.0).filter_map(|sun| Unit::try_new_and_get(sun.xy() * sign, 0.0).map(|(heading, run)| (*heading, -sign * sun.z / run))).collect_vec();
    let flat = |point: &Point3<f64>| Vector::new(point.x, point.y, 0.0);
    let tree = Bvh::from_iter(
        BvhBuildStrategy::default(),
        edges
            .iter()
            .map(|[start, end]| {
                let (start, end) = (flat(start), flat(end));
                Aabb::new(start.min(end), start.max(end))
            })
            .enumerate(),
    );

    let lift = cap.map(|cap| cap.get::<meter>());
    Ok(Zip::from(cells).par_map_collect(|cell| {
        directions
            .iter()
            .flat_map(|&(heading, slope)| {
                let ray = Ray::new(flat(cell), Vector::new(heading.x, heading.y, 0.0));
                tree.leaves(move |node| node.aabb().intersects_local_ray(&ray, f64::INFINITY)).filter_map(move |index| height(edges[index as usize], cell, heading, slope))
            })
            .chain(lift.map(|metres| cell.z + metres))
            .reduce(|left, right| sign * (sign * left).max(sign * right))
    }))
}

fn height([start, end]: [Point3<f64>; 2], cell: &Point3<f64>, heading: Vector2<f64>, slope: f64) -> Option<f64> {
    let (edge, offset) = (end.xy() - start.xy(), start.xy() - cell.xy());
    let across = heading.perp(&edge);
    let (distance, share) = (offset.perp(&edge) / across, offset.perp(&heading) / across);
    (distance >= 0.0 && (0.0..=1.0).contains(&share)).then(|| distance.mul_add(slope, (end.z - start.z).mul_add(share, start.z)))
}
