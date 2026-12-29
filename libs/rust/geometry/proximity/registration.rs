use core::borrow::Borrow;
use core::iter;
use core::num::NonZero;
use std::sync::OnceLock;

use kiddo::kd_tree::QueryScratch;
use kiddo::{Eytzinger, QueryResultItem};
use nalgebra::{Isometry3, Matrix3, Matrix6, Point3, Rotation3, SVD, SymmetricEigen, Translation3, Unit, UnitQuaternion, Vector3, Vector6, stack};
use nonempty_collections::{NESlice, NEVec};
use rasm_stats::OpenUnitInterval;
use rayon::iter::{IndexedParallelIterator as _, IntoParallelRefIterator as _, ParallelIterator as _};
use typed_floats::as_const;
use typed_floats::tf64::{PositiveFinite, StrictlyPositiveFinite};
use validated::Validated;

use crate::cloud::{Cloud, Decomposition, Neighborhood};
use crate::errors::{collect_finite, representable};
use crate::projections::{Projection, nearest_surface};
use crate::{Assembly, ProximityError};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub enum Target<'target> {
    Cloud(&'target Cloud),
    CloudPlanes(&'target Cloud, Neighborhood),
    Assembly(&'target Assembly),
    SurfacePlanes(&'target Assembly),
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
    pub decomposition: Decomposition = Decomposition { .. },
    pub residual_tolerance: PositiveFinite = as_const!(PositiveFinite, 64.0 * f64::EPSILON),
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Registration {
    pub pose: Isometry3<f64>,
    pub rms: f64,
    pub matched: NonZero<usize>,
    pub iterations: NonZero<usize>,
    pub converged: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, derive_more::Display)]
pub enum Shortfall {
    #[display("no correspondence inside the bound")]
    Unmatched,
    #[display("correspondences do not constrain a rigid update")]
    Degenerate,
}

#[derive(Debug, Clone, Copy)]
struct Correspondence {
    index: usize,
    moved: Point3<f64>,
    corresponding: Point3<f64>,
    normal: Option<Unit<Vector3<f64>>>,
    residual: f64,
    weight: f64,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [POINT_FITTING]

#[must_use]
pub fn fit<I>(pairs: I, decomposition: Decomposition) -> Option<Isometry3<f64>>
where I: IntoIterator<Item: Borrow<(Point3<f64>, Point3<f64>, StrictlyPositiveFinite)>, IntoIter: Clone> {
    fit_weighted(
        decomposition,
        pairs.into_iter().map(|pair| {
            let &(point, corresponding, weight) = pair.borrow();
            (point, corresponding, weight.get())
        }),
    )
}

fn fit_weighted(decomposition: Decomposition, pairs: impl Iterator<Item = (Point3<f64>, Point3<f64>, f64)> + Clone) -> Option<Isometry3<f64>> {
    let (first_source, first_target, _) = pairs.clone().next()?;
    let (source_min, source_max, target_min, target_max, weight_scale) = pairs.clone().try_fold(
        (first_source.coords, first_source.coords, first_target.coords, first_target.coords, 0.0_f64),
        |(source_min, source_max, target_min, target_max, weight_scale), (point, corresponding, weight)| {
            iter::chain(point.coords.iter(), corresponding.coords.iter())
                .all(|coordinate| coordinate.is_finite())
                .then(|| (source_min.inf(&point.coords), source_max.sup(&point.coords), target_min.inf(&corresponding.coords), target_max.sup(&corresponding.coords), weight_scale.max(weight)))
        },
    )?;
    let [(source_center, source_scale), (target_center, target_scale)] = [(source_min, source_max), (target_min, target_max)].map(|(low, high)| {
        let center = low.zip_map(&high, f64::midpoint);
        (center, (high - center).amax().max((low - center).amax()).max(f64::MIN_POSITIVE))
    });
    let normalized = pairs.map(|(point, corresponding, weight)| ((point.coords - source_center) / source_scale, (corresponding.coords - target_center) / target_scale, weight / weight_scale));

    let (total, source, target) = normalized
        .clone()
        .fold((0.0, Vector3::zeros(), Vector3::zeros()), |(total, source, target), (point, corresponding, weight)| (total + weight, source + point * weight, target + corresponding * weight));
    let (source, target) = (source / total, target / total);
    let covariance = normalized.map(|(point, corresponding, weight)| (point - source) * (corresponding - target).transpose() * weight).sum::<Matrix3<f64>>();

    let SVD { u: left, v_t: right, singular_values } =
        covariance.iter().all(|entry| entry.is_finite()).then(|| covariance.try_svd(true, true, decomposition.tolerance.get(), decomposition.iterations.get())).flatten()?;
    let (left, right) = left.zip(right.map(|transposed| transposed.transpose()))?;
    (singular_values.y > singular_values.x * f64::EPSILON * covariance.nrows() as f64)
        .then(|| {
            let rotation = UnitQuaternion::from_rotation_matrix(&Rotation3::from_matrix_unchecked(
                right * Matrix3::from_diagonal(&Vector3::new(1.0_f64, 1.0_f64, (right * left.transpose()).determinant().signum())) * left.transpose(),
            ));
            let translation = target_center - rotation * source_center + (target * target_scale - rotation * (source * source_scale));
            Isometry3::from_parts(Translation3::from(translation), rotation)
        })
        .filter(|pose| pose.translation.vector.iter().all(|coordinate| coordinate.is_finite()))
}

// --- [ITERATIVE_CLOSEST_POINT]

pub fn register(
    target: Target<'_>,
    source: NESlice<'_, Point3<f64>>,
    initial: Isometry3<f64>,
    Icp { iterations, tolerance, max_correspondence_distance, overlap, kernel, decomposition, residual_tolerance }: Icp,
) -> impl Iterator<Item = Result<Registration, NEVec<ProximityError>>> {
    let kept = overlap.map(|overlap| (overlap.into_inner() * source.len().get() as f64).ceil().to_int_saturating::<usize>());
    let normals = match target {
        Target::CloudPlanes(cloud, neighborhood) => Some((neighborhood, iter::repeat_n(OnceLock::new(), cloud.point_count()).collect::<Box<[_]>>())),
        Target::Cloud(_) | Target::Assembly(_) | Target::SurfacePlanes(_) => None,
    };
    let robust = move |residual: f64| match kernel {
        None => 1.0,
        Some(Kernel::Huber(scale)) => scale.get() / residual.max(scale.get()),
        Some(Kernel::Tukey(scale)) => {
            let ratio = residual.min(scale.get()) / scale.get();
            ratio.mul_add(-ratio, 1.0).powi(2)
        }
    };

    let estimate = move |cloud: &Cloud, item: usize, point: &Point3<f64>, scratch: &mut QueryScratch<Eytzinger, f64, 3>| {
        let (neighborhood, cache) = normals.as_ref()?;
        *cache[item].get_or_init(|| cloud.normal(point, *neighborhood, decomposition, None, scratch))
    };
    let find = move |index, moved: Point3<f64>, scratch: &mut QueryScratch<Eytzinger, f64, 3>| {
        let nearest = match target {
            Target::Cloud(cloud) | Target::CloudPlanes(cloud, _) =>
                cloud.closest(&moved, max_correspondence_distance, scratch).map(|QueryResultItem { point, item, distance }| (point, estimate(cloud, item, &point, scratch), distance)),
            Target::Assembly(assembly) | Target::SurfacePlanes(assembly) => nearest_surface(assembly, index, moved, max_correspondence_distance, matches!(target, Target::SurfacePlanes(_)))?
                .map(|(Projection { point, distance, .. }, normal)| (point, normal, distance.abs())),
        };
        Ok(nearest.map(|(corresponding, normal, distance)| {
            let residual = normal.map_or(distance, |normal| (moved - corresponding).dot(&normal).abs());
            Correspondence { index, moved, corresponding, normal, residual, weight: robust(residual) }
        }))
    };

    let step = move |pose: Isometry3<f64>, iteration: NonZero<usize>| -> Result<Registration, NEVec<ProximityError>> {
        let mut candidates = correspondences(source.as_ref(), &pose, &find)?;
        let shortfall = |shortfall| ProximityError::Unfitted { iteration, shortfall };
        kept.filter(|&count| count < candidates.len()).into_iter().for_each(|count| {
            candidates.select_nth_unstable_by(count, |left, right| left.residual.total_cmp(&right.residual).then(left.index.cmp(&right.index)));
            candidates.truncate(count);
        });
        candidates.retain(|pair| pair.weight > 0.0);
        let matched = NonZero::new(candidates.len()).ok_or_else(|| shortfall(Shortfall::Unmatched))?;

        let anchor = candidates[0].moved;
        let (span, residual_scale, max_weight) =
            candidates.iter().fold((0.0_f64, 0.0_f64, 0.0_f64), |(span, residual, weight), pair| (span.max((pair.moved - anchor).amax()), residual.max(pair.residual), weight.max(pair.weight)));
        let scale = span.max(residual_scale).max(f64::MIN_POSITIVE);
        let fitted = match target {
            Target::CloudPlanes(..) | Target::SurfacePlanes(_) if candidates.iter().any(|pair| pair.normal.is_some()) => planar(&pose, &candidates, anchor, scale, max_weight, decomposition),
            Target::Cloud(_) | Target::CloudPlanes(..) | Target::Assembly(_) | Target::SurfacePlanes(_) =>
                fit_weighted(decomposition, candidates.iter().map(|&Correspondence { index, corresponding, weight, .. }| (source.as_ref()[index], corresponding, weight))),
        }
        .ok_or_else(|| shortfall(Shortfall::Degenerate))?;

        let [before_sq, squared, total] = candidates.iter().fold([0.0; 3], |[before_sq, squared, total], &Correspondence { index, corresponding, normal, residual, weight, .. }| {
            let weight = weight / max_weight;
            let offset = fitted.transform_point(&source.as_ref()[index]) - corresponding;
            let squared_error = normal.map_or_else(|| (offset / scale).norm_squared(), |normal| (offset.dot(&normal) / scale).powi(2));
            [(residual / scale).powi(2).mul_add(weight, before_sq), squared_error.mul_add(weight, squared), total + weight]
        });
        let (before_rms, rms) = ((before_sq / total).sqrt(), (squared / total).sqrt());
        let exact = rms <= (span / scale) * residual_tolerance.get();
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

fn correspondences(
    source: &[Point3<f64>],
    pose: &Isometry3<f64>,
    find: impl Fn(usize, Point3<f64>, &mut QueryScratch<Eytzinger, f64, 3>) -> Result<Option<Correspondence>, ProximityError> + Sync,
) -> Result<Vec<Correspondence>, NEVec<ProximityError>> {
    collect_finite(|invalid| {
        source
            .par_iter()
            .enumerate()
            .map_init(QueryScratch::default, |scratch, (index, point)| {
                let moved = pose.transform_point(point);
                match moved {
                    moved if representable(&moved) => find(index, moved, scratch).transpose(),
                    _ => {
                        invalid.lock().push(index);
                        None
                    }
                }
            })
            .flatten()
            .collect::<Validated<Vec<_>, _>>()
    })?
    .ok()
}

fn planar(pose: &Isometry3<f64>, pairs: &[Correspondence], anchor: Point3<f64>, scale: f64, max_weight: f64, decomposition: Decomposition) -> Option<Isometry3<f64>> {
    let (hessian, gradient) = pairs.iter().fold((Matrix6::zeros(), Vector6::zeros()), |(hessian, gradient), &Correspondence { moved, corresponding, normal, weight, .. }| {
        let weight = weight / max_weight;
        let arm = (moved - anchor) / scale;
        let offset = moved - corresponding;
        match normal {
            Some(normal) => {
                let angular = arm.cross(&normal);
                let row = Vector6::new(angular.x, angular.y, angular.z, normal.x, normal.y, normal.z);
                (hessian + row * row.transpose() * weight, gradient - row * (offset.dot(&normal) / scale * weight))
            }
            None => {
                let jacobian = stack![-arm.cross_matrix(), Matrix3::identity()];
                let transpose = jacobian.transpose() * weight;
                (hessian + transpose * jacobian, gradient - transpose * (offset / scale))
            }
        }
    });

    let SymmetricEigen { eigenvalues, eigenvectors } = hessian.try_symmetric_eigen(decomposition.tolerance.get(), decomposition.iterations.get())?;
    let cutoff = eigenvalues.max() * f64::EPSILON * hessian.nrows() as f64;
    (eigenvalues.iter().filter(|&&value| value > cutoff).count() >= 3).then_some(())?;
    let components = eigenvectors.transpose() * gradient;
    let increment = eigenvectors
        * components.zip_map(&eigenvalues, |component, value| match value {
            value if value > cutoff => component / value,
            _ => 0.0,
        });
    increment.iter().all(|entry| entry.is_finite()).then(|| {
        let rotation = UnitQuaternion::from_scaled_axis(increment.fixed_rows::<3>(0).into_owned());
        let translation = rotation * (pose.translation.vector - anchor.coords) + anchor.coords + increment.fixed_rows::<3>(3) * scale;
        Isometry3::from_parts(Translation3::from(translation), rotation * pose.rotation)
    })
}
