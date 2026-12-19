use core::borrow::Borrow;
use core::iter;
use core::num::NonZero;
use std::sync::OnceLock;

use itertools::Either;
use kiddo::QueryResultItem;
use nalgebra::{Isometry3, Matrix3, Matrix6, Point3, Rotation3, SVD, Translation3, Unit, UnitQuaternion, Vector3, Vector6};
use nonempty_collections::{NESlice, NEVec};
use rasm_stats::OpenUnitInterval;
use rayon::iter::{IndexedParallelIterator as _, IntoParallelIterator as _, IntoParallelRefIterator as _, ParallelIterator as _};
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use validated::Validated;

use crate::cloud::{Cloud, Neighborhood};
use crate::errors::bounded;
use crate::projections::{Projection, nearest_surface};
use crate::{Assembly, ProximityError};

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub enum Target<'target> {
    Cloud(&'target Cloud),
    Assembly(&'target Assembly),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Metric {
    Point,
    Plane(Neighborhood),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kernel {
    Huber(StrictlyPositiveFinite),
    Tukey(StrictlyPositiveFinite),
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Icp {
    pub iterations: NonZero<usize>,
    pub tolerance: OpenUnitInterval,
    pub max_correspondence_distance: Option<PositiveFinite> = None,
    pub overlap: Option<OpenUnitInterval> = None,
    pub kernel: Option<Kernel> = None,
    pub metric: Metric = Metric::Point,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Shortfall {
    #[display("no correspondence inside the bound")]
    Unmatched,
    #[display("no rigid fit from collinear or coincident correspondences")]
    Degenerate,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Registration {
    pub pose: Isometry3<f64>,
    pub rms: f64,
    pub matched: NonZero<usize>,
    pub iterations: NonZero<usize>,
    pub converged: bool,
}

#[derive(Debug, Clone, Copy)]
struct Correspondence<'point> {
    index: usize,
    point: &'point Point3<f64>,
    moved: &'point Point3<f64>,
    corresponding: Point3<f64>,
    normal: Option<Unit<Vector3<f64>>>,
    residual: f64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn fit<I>(pairs: I) -> Option<Isometry3<f64>>
where I: IntoIterator<Item: Borrow<(Point3<f64>, Point3<f64>, StrictlyPositiveFinite)>, IntoIter: Clone> {
    fit_weighted(pairs.into_iter().map(|pair| {
        let &(point, corresponding, weight) = pair.borrow();
        (point, corresponding, weight.get())
    }))
}

fn fit_weighted(pairs: impl Iterator<Item = (Point3<f64>, Point3<f64>, f64)> + Clone) -> Option<Isometry3<f64>> {
    let [source_scale, target_scale, weight_scale] =
        <[f64; 3]>::from(pairs.clone().fold(Vector3::zeros(), |scales, (point, corresponding, weight)| scales.sup(&Vector3::new(point.coords.amax(), corresponding.coords.amax(), weight))))
            .map(|scale| scale.max(f64::MIN_POSITIVE));
    let normalized = pairs.map(|(point, corresponding, weight)| (point.coords / source_scale, corresponding.coords / target_scale, weight / weight_scale));
    let (total, source, target) = normalized
        .clone()
        .fold((0.0, Vector3::zeros(), Vector3::zeros()), |(total, source, target), (point, corresponding, weight)| (total + weight, source + point * weight, target + corresponding * weight));
    let (source, target) = (total > 0.0).then(|| (source / total, target / total))?;
    let covariance = normalized.map(|(point, corresponding, weight)| (point - source) * (corresponding - target).transpose() * weight).sum::<Matrix3<f64>>();
    let SVD { u: left, v_t: right, singular_values } = covariance.iter().all(|entry| entry.is_finite()).then(|| covariance.try_svd(true, true, f64::EPSILON, 64)).flatten()?;
    let (left, right) = left.zip(right.map(|transposed| transposed.transpose()))?;
    (singular_values.y > singular_values.x * f64::EPSILON * covariance.nrows() as f64)
        .then(|| {
            let rotation = UnitQuaternion::from_rotation_matrix(&Rotation3::from_matrix_unchecked(
                right * Matrix3::from_diagonal(&Vector3::new(1.0_f64, 1.0_f64, (right * left.transpose()).determinant().signum())) * left.transpose(),
            ));
            Isometry3::from_parts(Translation3::from(target * target_scale - rotation * (source * source_scale)), rotation)
        })
        .filter(|pose| pose.translation.vector.iter().all(|coordinate| coordinate.is_finite()))
}

pub fn register(
    target: Target<'_>,
    source: NESlice<'_, Point3<f64>>,
    initial: Isometry3<f64>,
    Icp { iterations, tolerance, max_correspondence_distance, overlap, kernel, metric }: Icp,
) -> impl Iterator<Item = Result<Registration, NEVec<ProximityError>>> {
    let kept = overlap.map(|overlap| (overlap.into_inner() * source.len().get() as f64).ceil().to_int_saturating::<usize>());
    let normals = match (target, metric) {
        (Target::Cloud(cloud), Metric::Plane(neighborhood)) => Some((neighborhood, iter::repeat_n(OnceLock::new(), cloud.point_count()).collect::<Box<[_]>>())),
        (Target::Cloud(_), Metric::Point) | (Target::Assembly(_), Metric::Point | Metric::Plane(_)) => None,
    };
    let estimate = move |item: usize, moved: &Point3<f64>, corresponding: Point3<f64>, distance: f64, scratch: &mut Vec<Point3<f64>>| match (target, metric, &normals) {
        (Target::Cloud(cloud), Metric::Plane(_), Some((neighborhood, normals))) => {
            let normal = *normals[item].get_or_init(|| cloud.normal(&corresponding, *neighborhood, None, scratch));
            (normal, normal.map_or(distance, |normal| (moved - corresponding).dot(&normal).abs()))
        }
        (Target::Assembly(_), Metric::Plane(_), _) => (Unit::try_new(moved - corresponding, 0.0), distance.abs()),
        (Target::Cloud(_), Metric::Plane(_), None) | (Target::Cloud(_) | Target::Assembly(_), Metric::Point, _) => (None, distance.abs()),
    };
    let robust = move |residual: f64| match kernel {
        None => 1.0,
        Some(Kernel::Huber(scale)) => scale.get() / residual.max(scale.get()),
        Some(Kernel::Tukey(scale)) => {
            let ratio = residual.min(scale.get()) / scale.get();
            ratio.mul_add(-ratio, 1.0).powi(2)
        }
    };
    let projected = |surface: Option<Projection>| surface.map(|Projection { point, element, distance, .. }| (point, element, distance));
    let nearest = move |index, moved: &Point3<f64>| match target {
        Target::Cloud(cloud) => Ok(cloud.closest(moved, max_correspondence_distance).map(|QueryResultItem { point, item, distance }| (point, item, distance))),
        Target::Assembly(assembly) => nearest_surface(assembly, index, *moved, max_correspondence_distance).map(projected),
    };
    let squared_residual = |normal: Option<Unit<Vector3<f64>>>, offset: Vector3<f64>| match normal {
        Some(normal) => offset.dot(&normal).powi(2),
        None => offset.norm_squared(),
    };
    let mut transformed = Vec::new();
    let mut step = move |pose: Isometry3<f64>, iteration: NonZero<usize>| -> Result<Registration, NEVec<ProximityError>> {
        source.as_ref().par_iter().map(|point| pose.transform_point(point)).collect_into_vec(&mut transformed);
        bounded(&transformed)?;
        let mut candidates = (source.as_ref(), transformed.as_slice())
            .into_par_iter()
            .enumerate()
            .map_init(Vec::new, |scratch, (index, (point, moved))| {
                nearest(index, moved).transpose().map(|outcome| {
                    let (corresponding, item, distance) = outcome?;
                    let (normal, residual) = estimate(item, moved, corresponding, distance, scratch);
                    Ok(Correspondence { index, point, moved, corresponding, normal, residual })
                })
            })
            .flatten()
            .collect::<Validated<Vec<_>, _>>()
            .ok()?;
        let shortfall = |shortfall| ProximityError::Unfitted { iteration, shortfall };
        let rank = |left: &Correspondence<'_>, right: &Correspondence<'_>| left.residual.total_cmp(&right.residual).then_with(|| left.index.cmp(&right.index));
        let retained = match kept {
            Some(count) if count < candidates.len() => candidates.select_nth_unstable_by(count, rank).0,
            Some(_) | None => candidates.as_slice(),
        };
        let pairs = retained.iter().map(|pair| (pair, robust(pair.residual))).filter(|&(_, weight)| weight > 0.0);
        let matched = NonZero::new(pairs.clone().count()).ok_or_else(|| shortfall(Shortfall::Unmatched))?;
        let fitted = match metric {
            Metric::Point => fit_weighted(pairs.clone().map(|(&Correspondence { point: &point, corresponding, .. }, weight)| (point, corresponding, weight))),
            Metric::Plane(_) => planar(&pose, pairs.clone()),
        }
        .ok_or_else(|| shortfall(Shortfall::Degenerate))?;
        let scale = pairs.clone().map(|(pair, _)| pair.corresponding.coords.amax().max(pair.moved.coords.amax())).fold(f64::MIN_POSITIVE, f64::max);
        let [before_sq, squared, total] = pairs.fold([0.0; 3], |[before_sq, squared, total], (Correspondence { point, moved, corresponding, normal, .. }, weight)| {
            let before_err = squared_residual(*normal, (*moved - corresponding) / scale);
            let after_err = squared_residual(*normal, (fitted.transform_point(point) - corresponding) / scale);
            [before_err.mul_add(weight, before_sq), after_err.mul_add(weight, squared), total + weight]
        });
        let (before_rms, rms) = ((before_sq / total).sqrt(), (squared / total).sqrt());
        let exact = rms <= 64.0 * f64::EPSILON;
        let stationary = before_rms > 0.0 && (before_rms - rms).abs() <= tolerance.into_inner() * before_rms;
        let rms = rms * scale;
        rms.is_finite().ok_or_else(|| shortfall(Shortfall::Degenerate))?;
        Ok(Registration { pose: fitted, rms, matched, iterations: iteration, converged: exact || stationary })
    };
    iter::successors(Some(NonZero::<usize>::MIN), |index| index.checked_add(1)).take(iterations.get()).scan(Some(initial), move |next, iteration| {
        let pose = next.take()?;
        let result = iter::chain(pose.translation.vector.iter(), pose.rotation.coords.iter())
            .all(|coordinate| coordinate.is_finite())
            .ok_or_else(|| ProximityError::Pose { pose }.into())
            .and_then(|()| step(pose, iteration));
        Some(result.inspect(|registration| {
            *next = (!registration.converged).then_some(registration.pose);
        }))
    })
}

fn planar<'pair, 'point>(pose: &Isometry3<f64>, pairs: impl Iterator<Item = (&'pair Correspondence<'point>, f64)> + Clone) -> Option<Isometry3<f64>>
where 'point: 'pair {
    let anchor = pairs.clone().next()?.0.moved;
    let scale = pairs.clone().map(|(pair, _)| (pair.moved - anchor).amax()).fold(f64::MIN_POSITIVE, f64::max);
    let (hessian, gradient) = pairs
        .flat_map(|(Correspondence { moved, corresponding, normal, .. }, weight)| {
            let directions = normal.map_or_else(|| Either::Right([Vector3::x_axis(), Vector3::y_axis(), Vector3::z_axis()].into_iter()), |normal| Either::Left(iter::once(normal)));
            directions.map(move |direction| {
                let arm = ((*moved - anchor) / scale).cross(&direction);
                (Vector6::from_iterator(iter::chain(arm.iter(), direction.iter()).copied()), ((*moved - corresponding) / scale).dot(&direction), weight)
            })
        })
        .fold((Matrix6::zeros(), Vector6::zeros()), |(hessian, gradient), (row, residual, weight)| (hessian + row * row.transpose() * weight, gradient - row * (residual * weight)));
    let factor = hessian.cholesky()?;
    let pivots = factor.l().diagonal();
    (pivots.min() > pivots.max() * f64::EPSILON.sqrt()).then_some(())?;
    let increment = factor.solve(&gradient);
    increment.iter().all(|entry| entry.is_finite()).then(|| {
        let rotation = UnitQuaternion::from_scaled_axis(increment.fixed_rows::<3>(0).into_owned());
        let translation = rotation * (pose.translation.vector - anchor.coords) + anchor.coords + increment.fixed_rows::<3>(3) * scale;
        Isometry3::from_parts(Translation3::from(translation), rotation * pose.rotation)
    })
}
