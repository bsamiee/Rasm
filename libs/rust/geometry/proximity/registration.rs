use core::borrow::Borrow;
use core::iter;
use core::num::NonZero;
use std::sync::OnceLock;

use itertools::{Either, Itertools as _};
use kiddo::QueryResultItem;
use nalgebra::{Isometry3, Matrix3, Matrix6, Point3, Rotation3, SVD, Translation3, Unit, UnitQuaternion, Vector3, Vector6};
use nonempty_collections::{NESlice, NEVec};
use rasm_stats::OpenUnitInterval;
use rayon::iter::{IndexedParallelIterator as _, IntoParallelIterator as _, IntoParallelRefIterator as _, ParallelIterator as _};
use typed_floats::InvalidNumber;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use validated::Validated;

use crate::cloud::{Cloud, Neighborhood};
use crate::projections::{Projection, nearest_surface};
use crate::{Assembly, ProximityError, Shortfall};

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
    point: &'point Point3<f64>,
    moved: &'point Point3<f64>,
    corresponding: Point3<f64>,
    normal: Option<Unit<Vector3<f64>>>,
    weight: StrictlyPositiveFinite,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[must_use]
pub fn fit<I>(pairs: I) -> Option<Isometry3<f64>>
where I: IntoIterator<Item: Borrow<(Point3<f64>, Point3<f64>, StrictlyPositiveFinite)>, IntoIter: Clone> {
    let pairs = pairs.into_iter();
    let (total, source, target) = pairs.clone().fold((0.0_f64, Vector3::<f64>::zeros(), Vector3::<f64>::zeros()), |(total, source, target), pair| {
        let &(point, corresponding, weight) = pair.borrow();
        (total + weight.get(), source + point.coords * weight.get(), target + corresponding.coords * weight.get())
    });
    let (source, target) = (total.is_finite() && total > 0.0).then(|| (source / total, target / total))?;
    let covariance = pairs
        .map(|pair| {
            let &(point, corresponding, weight) = pair.borrow();
            (point.coords - source) * (corresponding.coords - target).transpose() * weight.get()
        })
        .sum::<Matrix3<f64>>();
    let SVD { u: left, v_t: right, singular_values } = covariance.svd(true, true);
    let (left, right) = left.zip(right.map(|transposed| transposed.transpose()))?;
    (singular_values.y > singular_values.x * f64::EPSILON * covariance.nrows() as f64).then(|| {
        let rotation = UnitQuaternion::from_rotation_matrix(&Rotation3::from_matrix_unchecked(
            right * Matrix3::from_diagonal(&Vector3::new(1.0_f64, 1.0_f64, (right * left.transpose()).determinant().signum())) * left.transpose(),
        ));
        Isometry3::from_parts(Translation3::from(target - rotation * source), rotation)
    })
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
    let estimate = move |item: usize, moved: &Point3<f64>, corresponding: Point3<f64>, distance: f64| match (target, metric, &normals) {
        (Target::Cloud(cloud), Metric::Plane(_), Some((neighborhood, normals))) => {
            let normal = *normals[item].get_or_init(|| cloud.normal(&corresponding, *neighborhood, None));
            (normal, normal.map_or(distance, |normal| (moved - corresponding).dot(&normal).abs()))
        }
        (Target::Assembly(_), Metric::Plane(_), _) => (Unit::try_new(moved - corresponding, 0.0), distance.abs()),
        (Target::Cloud(_), Metric::Plane(_), None) | (Target::Cloud(_) | Target::Assembly(_), Metric::Point, _) => (None, distance.abs()),
    };
    let directions =
        |normal: Option<Unit<Vector3<f64>>>| normal.map_or_else(|| Either::Right([Vector3::x_axis(), Vector3::y_axis(), Vector3::z_axis()].into_iter()), |normal| Either::Left(iter::once(normal)));
    let robust = move |residual: f64| match kernel {
        None => 1.0,
        Some(Kernel::Huber(scale)) => (scale.get() / residual).min(1.0),
        Some(Kernel::Tukey(scale)) => (residual / scale.get()).mul_add(-(residual / scale.get()), 1.0).max(0.0).powi(2),
    };
    let planar = move |pose: &Isometry3<f64>, pairs: &[Correspondence<'_>]| {
        let (hessian, gradient) = pairs
            .iter()
            .flat_map(|&Correspondence { moved, corresponding, normal, weight, .. }| {
                directions(normal).map(move |direction| {
                    (Vector6::from_iterator(iter::chain(moved.coords.cross(&direction).iter(), direction.iter()).copied()), (moved - corresponding).dot(&direction), weight.get())
                })
            })
            .fold((Matrix6::<f64>::zeros(), Vector6::<f64>::zeros()), |(hessian, gradient), (row, residual, weight)| (hessian + row * row.transpose() * weight, gradient - row * (residual * weight)));
        hessian.cholesky().map(|llt| {
            let increment = llt.solve(&gradient);
            let rotation = UnitQuaternion::from_scaled_axis(increment.fixed_rows::<3>(0).into_owned());
            Isometry3::from_parts(Translation3::from(rotation * pose.translation.vector + increment.fixed_rows::<3>(3)), rotation * pose.rotation)
        })
    };
    let projected = |surface: Option<Projection>| surface.map(|Projection { point, element, distance, .. }| (point, element, distance));
    let nearest = move |index, moved: &Point3<f64>| match target {
        Target::Cloud(cloud) => Ok(cloud.closest(moved, max_correspondence_distance).map(|QueryResultItem { point, item, distance }| (point, item, distance))),
        Target::Assembly(assembly) => nearest_surface(assembly, index, *moved, max_correspondence_distance).map(projected),
    };
    let weighing = move |distance| {
        let weight = robust(distance);
        (weight > 0.0).then(|| StrictlyPositiveFinite::new(weight)).transpose()
    };
    let squared_residual = |normal: Option<Unit<Vector3<f64>>>, offset: Vector3<f64>| match normal {
        Some(normal) => offset.dot(&normal).powi(2),
        None => offset.norm_squared(),
    };
    let mut transformed = Vec::new();
    let mut step = move |pose: Isometry3<f64>, iteration: NonZero<usize>| -> Result<Registration, NEVec<ProximityError>> {
        source.as_ref().par_iter().map(|point| pose.transform_point(point)).collect_into_vec(&mut transformed);
        crate::bounded(&transformed)?;
        let candidates = (source.as_ref(), transformed.as_slice())
            .into_par_iter()
            .enumerate()
            .filter_map(|(index, (source_point, moved))| {
                let evaluated = |(point, item, distance)| (source_point, moved, point, estimate(item, moved, point, distance));
                nearest(index, moved).map(|outcome| outcome.map(evaluated)).transpose()
            })
            .collect::<Validated<Vec<_>, _>>()
            .ok()?;
        let shortfall = |shortfall| ProximityError::Unfitted { iteration, shortfall };
        let pairs = match kept {
            None => candidates.into_iter(),
            Some(count) => candidates.into_iter().k_smallest_by(count, |(_, _, _, (_, left)), (_, _, _, (_, right))| left.total_cmp(right)),
        }
        .filter_map(|(point, moved, corresponding, (normal, distance))| {
            let weighted = |weight| Correspondence { point, moved, corresponding, normal, weight };
            weighing(distance).transpose().map(|weight| weight.map(weighted))
        })
        .collect::<Result<Vec<Correspondence<'_>>, _>>()
        .map_err(|(InvalidNumber::Zero | InvalidNumber::Negative | InvalidNumber::Positive | InvalidNumber::NaN | InvalidNumber::Infinite)| shortfall(Shortfall::Degenerate))?;
        let matched = NonZero::new(pairs.len()).ok_or_else(|| shortfall(Shortfall::Unmatched))?;
        let fitted = match metric {
            Metric::Point => fit(pairs.iter().map(|&Correspondence { point: &point, corresponding, weight, .. }| (point, corresponding, weight))),
            Metric::Plane(_) => planar(&pose, &pairs),
        }
        .ok_or_else(|| shortfall(Shortfall::Degenerate))?;
        let [before_sq, squared, total, scale] = pairs.iter().fold([0.0_f64; 4], |[before_sq, squared, total, scale], &Correspondence { point, moved, corresponding, normal, weight }| {
            let before_err = squared_residual(normal, moved - corresponding);
            let after_err = squared_residual(normal, fitted.transform_point(point) - corresponding);
            [before_err.mul_add(weight.get(), before_sq), after_err.mul_add(weight.get(), squared), total + weight.get(), scale.max(corresponding.coords.norm()).max(moved.coords.norm())]
        });
        let (before_rms, rms) = ((before_sq / total).sqrt(), (squared / total).sqrt());
        let exact = rms <= 64.0 * f64::EPSILON * scale.max(1.0);
        let stationary = before_rms > 0.0 && (before_rms - rms).abs() <= tolerance.into_inner() * before_rms;
        Ok(Registration { pose: fitted, rms, matched, iterations: iteration, converged: exact || stationary })
    };
    let first = try bikeshed Result<_, NEVec<ProximityError>> {
        iter::chain(initial.translation.vector.iter(), initial.rotation.coords.iter()).all(|coordinate| coordinate.is_finite()).ok_or(ProximityError::Pose { pose: initial })?;
        step(initial, NonZero::<usize>::MIN)?
    };
    iter::successors(Some(first), move |previous| match previous {
        Ok(Registration { pose, rms, matched, iterations: done, converged: false }) if let Some(iteration) = done.checked_add(1).filter(|&iteration| iteration <= iterations) =>
            Some(step(*pose, iteration).map(|next| Registration { converged: next.converged || (next.matched == *matched && (rms - next.rms).abs() <= tolerance.into_inner() * rms), ..next })),
        Ok(_) | Err(_) => None,
    })
}
