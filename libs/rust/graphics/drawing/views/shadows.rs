use core::f64::consts::PI;
use core::iter;
use std::borrow::Cow;
use std::collections::HashMap;

use itertools::{Itertools as _, izip};
use kurbo::{BezPath, PathEl, flatten};
use linesweeper::{BinaryOp, FillRule};
use manifold_rust::cancel::{self, CancelToken};
use nalgebra::{Isometry3, Orthographic3, Point3, Translation3, UnitQuaternion, UnitVector3, Vector3, Vector4};
use nonempty_collections::NEVec;
use parry3d_f64::bounding_volume::BoundingVolume as _;
use parry3d_f64::math::Vector;
use parry3d_f64::query::details::line_toi_with_halfspace;
use rasm_mesh::Source;
use rayon::iter::{IntoParallelIterator as _, IntoParallelRefIterator as _, ParallelIterator as _};
use rayon::join;
use validated::Validated;

use super::edges::outline;
use super::faces::{Face, visible};
use super::visibility::Lines;
use super::{Frame, Prepared, Projection, Scene, View, ViewError};
use crate::LineworkError;
use crate::regions::{Region, boolean};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn shadows(view: &View, sun: UnitVector3<f64>, token: Option<&CancelToken>) -> Result<Vec<Face>, NEVec<ViewError>> {
    let View { frame, scene, lines, crease, tolerance } = view;
    let reach = tolerance.get();
    let keys = scene
        .bodies
        .par_iter()
        .map(|Prepared { mesh, sources, .. }| {
            let sources = sources.as_deref()?;
            let seeds = izip!(0_u32.., mesh.triangles(), sources.iter())
                .filter_map(|(index, triangle, source)| source.map(|source| (source, (index, triangle))))
                .into_group_map()
                .into_iter()
                .map(|(source, members)| {
                    let (normal, offset) = members
                        .iter()
                        .max_by(|(_, left), (_, right)| left.area().total_cmp(&right.area()))
                        .and_then(|(_, reference)| {
                            let normal = reference.robust_scaled_normal().try_normalize()?;
                            Some((normal, normal.dot(reference.a)))
                        })
                        .unwrap_or((Vector::ZERO, 0.0));
                    let flat = members.iter().flat_map(|(_, triangle)| triangle.vertices()).all(|&corner| (normal.dot(corner) - offset).abs() <= reach);
                    (source, members.first().filter(|_| flat).map(|&(first, _)| first))
                })
                .collect::<HashMap<_, _>>();
            seeds.values().any(Option::is_none).then(|| {
                izip!(0_u32.., sources.iter())
                    .map(|(index, &source)| {
                        let source = source?;
                        Some(Source { face: seeds[&source].unwrap_or(index), ..source })
                    })
                    .collect::<Vec<_>>()
            })
        })
        .collect::<Vec<_>>();
    let (planar, origins) = match keys.iter().any(Option::is_some).then_some(keys) {
        None => (Cow::Borrowed(scene.as_ref()), HashMap::new()),
        Some(keys) => {
            let origins = iter::zip(&scene.bodies, &keys)
                .filter_map(|(prepared, keys)| keys.as_ref().map(|keys| (prepared, keys)))
                .flat_map(|(prepared, keys)| iter::zip(keys, prepared.sources.iter().flat_map(|sources| sources.iter())).filter_map(|(&key, &source)| Some(((prepared.body, key?), source?))))
                .collect();
            let bodies = iter::zip(&scene.bodies, keys).map(|(body, keys)| keys.map_or_else(|| body.clone(), |sources| Prepared { sources: Some(sources.into()), ..body.clone() })).collect();
            (Cow::Owned(Scene { bodies, assembly: scene.assembly.clone() }), origins)
        }
    };
    scene.bodies.iter().map(|prepared| prepared.mesh.local_aabb()).reduce(|left, right| left.merged(&right)).map_or_else(
        || Ok(Vec::new()),
        |bounds| {
            let sphere = bounds.bounding_sphere();
            let radius = sphere.radius() + reach;
            let light = Frame::new(
                Isometry3::from_parts(
                    Translation3::from(Vector3::from(sphere.center()) + sun.scale(radius)),
                    UnitQuaternion::rotation_between_axis(&Vector3::z_axis(), &sun).unwrap_or_else(|| UnitQuaternion::from_axis_angle(&Vector3::x_axis(), PI)),
                )
                .inverse(),
                Projection::Parallel { volume: Orthographic3::new(-radius, radius, -radius, radius, 0.0, 2.0 * radius), .. },
            )?;
            let faced = |seen: &Frame, outline: &Lines| {
                (!cancel::is_cancelled(token)).ok_or(ViewError::Cancelled)?;
                visible(seen, &planar, outline, *tolerance)
            };
            let outlined = |seen: &Frame| {
                (!cancel::is_cancelled(token)).ok_or(ViewError::Cancelled)?;
                outline(seen, &planar, *crease, *tolerance).map_err(NEVec::from).and_then(|outlined| faced(seen, &outlined))
            };
            let (sunward, viewed) = join(
                || outlined(&light),
                || match &planar {
                    Cow::Owned(_) => outlined(frame),
                    Cow::Borrowed(_) => faced(frame, lines),
                },
            );
            let (lit, receivers) = sunward
                .map_or_else(Validated::Fail, Validated::Good)
                .map2(viewed.map_or_else(Validated::Fail, Validated::Good), |outcomes, receivers| {
                    (outcomes.into_iter().map(|(Face { body, source, region, .. }, _)| ((body, source), region)).collect::<HashMap<_, _>>(), receivers)
                })
                .ok()?;
            let mapped = |(anchor, normal): (Point3<f64>, UnitVector3<f64>), path: &BezPath| -> Result<BezPath, LineworkError> {
                let normalized = light.picture.inverse();
                let mut flattened = BezPath::new();
                flatten(path, reach, |element| flattened.push(element));
                let projected = flattened
                    .elements()
                    .iter()
                    .filter_map(PathEl::end_point)
                    .map(|point| {
                        let (near, segment) = light.ray(normalized * point);
                        let time = line_toi_with_halfspace(Vector::from(anchor.coords), Vector::from(normal.into_inner()), Vector::from(near.coords), Vector::from(segment))
                            .ok_or(linesweeper::Error::Infinity)?;
                        let homogeneous = frame.clip(&(near + segment * time));
                        homogeneous.iter().copied().all(f64::is_finite).then_some(homogeneous).ok_or(linesweeper::Error::Infinity)
                    })
                    .collect::<Result<Vec<_>, _>>()?;
                let points = clipped(projected).into_iter().map(|point| frame.picture(point).ok_or(linesweeper::Error::Infinity)).collect::<Result<Vec<_>, _>>()?;
                Ok(match &points {
                    [first, rest @ ..] if rest.len() >= 2 => iter::once(PathEl::MoveTo(*first)).chain(rest.iter().copied().map(PathEl::LineTo)).chain(iter::once(PathEl::ClosePath)).collect(),
                    _ => BezPath::new(),
                })
            };
            let noise = f64::EPSILON.sqrt();
            let shaded = |body, key, normal, shade: Region| {
                let source = origins.get(&(body, key)).copied().unwrap_or(key);
                (!shade.contours.is_empty()).then_some(Face { body, source, normal, region: shade })
            };
            let obscured = |sunlit: &Region, region: &Region, anchor, normal| {
                sunlit
                    .contours
                    .iter()
                    .map(|contour| mapped((anchor, normal), &contour.path))
                    .flatten_ok()
                    .collect::<Result<BezPath, _>>()
                    .and_then(|pictured| Region::new(pictured, FillRule::NonZero, *tolerance))
                    .and_then(|lit_region| boolean(region, [&lit_region], BinaryOp::Difference, *tolerance))
            };
            receivers
                .into_par_iter()
                .filter_map(|(Face { body, source: key, normal, region }, anchor)| {
                    match lit.get(&(body, key)).filter(|_| normal.dot(&sun) > noise) {
                        None => Ok(region),
                        Some(sunlit) => obscured(sunlit, &region, anchor, normal),
                    }
                    .map(|shade| shaded(body, key, normal, shade))
                    .map_err(|refusal| ViewError::Region { body, source: refusal })
                    .transpose()
                })
                .collect::<Validated<Vec<_>, _>>()
                .ok()
        },
    )
}

fn clipped(mut ring: Vec<Vector4<f64>>) -> Vec<Vector4<f64>> {
    let mut buffer = Vec::new();
    [0, 1, 2].into_iter().cartesian_product([-1.0_f64, 1.0]).for_each(|(axis, sign)| {
        buffer.clear();
        buffer.extend(ring.iter().circular_array_windows().flat_map(|[start, end]| {
            let [before, after] = [sign.mul_add(start[axis], start.w), sign.mul_add(end[axis], end.w)];
            [((before >= 0.0) != (after >= 0.0)).then(|| start.lerp(end, before / (before - after))), (after >= 0.0).then_some(*end)].into_iter().flatten()
        }));
        core::mem::swap(&mut ring, &mut buffer);
    });
    ring
}
