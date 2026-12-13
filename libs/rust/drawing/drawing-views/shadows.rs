use core::f64::consts::PI;
use core::iter;
use std::borrow::Cow;
use std::collections::HashMap;
use std::sync::Arc;

use itertools::{Itertools as _, izip};
use kurbo::{BezPath, PathEl, flatten};
use linesweeper::{BinaryOp, FillRule};
use manifold_rust::cancel::{self, CancelToken};
use nalgebra::{Isometry3, Orthographic3, Point3, Translation3, UnitQuaternion, UnitVector3, Vector3, Vector4};
use nonempty_collections::NEVec;
use parry3d_f64::bounding_volume::BoundingVolume as _;
use parry3d_f64::math::Vector;
use parry3d_f64::query::details::line_toi_with_halfspace;
use parry3d_f64::shape::Triangle;
use rasm_drawing::regions::boolean;
use rasm_drawing::{LineworkError, Region};
use rasm_mesh::Source;
use rayon::iter::{IntoParallelIterator as _, IntoParallelRefIterator as _, ParallelIterator as _};
use rayon::join;
use validated::Validated;

use crate::faces::{Face, visible};
use crate::visibility::Lines;
use crate::{Frame, Operation, Prepared, Projection, Scene, View, ViewsError, clip, outline, picture, ray};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn shadows(view: &View, sun: UnitVector3<f64>, token: Option<&CancelToken>) -> Result<Vec<Face>, NEVec<ViewsError>> {
    let View { frame, scene, lines, crease, tolerance } = view;
    let reach = tolerance.get();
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
            let seed = |members: &[(u32, Triangle)]| {
                let flat = members
                    .iter()
                    .max_by(|(_, left), (_, right)| left.area().total_cmp(&right.area()))
                    .and_then(|(_, reference)| reference.robust_scaled_normal().try_normalize().map(|normal| (normal, normal.dot(reference.a))))
                    .is_none_or(|(normal, offset)| members.iter().all(|(_, triangle)| triangle.vertices().iter().all(|&corner| (normal.dot(corner) - offset).abs() <= reach)));
                members.first().filter(|_| flat).map(|&(first, _)| first)
            };
            let keyed = |Prepared { mesh, sources, .. }: &Prepared| {
                let seeds = izip!(0_u32.., mesh.triangles(), sources)
                    .filter_map(|(index, triangle, source)| source.map(|source| (source, (index, triangle))))
                    .into_group_map()
                    .into_iter()
                    .map(|(source, members)| (source, seed(&members)))
                    .collect::<HashMap<_, _>>();
                seeds
                    .values()
                    .any(Option::is_none)
                    .then(|| izip!(0_u32.., sources).map(|(index, source)| source.map(|source| Source { face: seeds[&source].unwrap_or(index), ..source })).collect::<Vec<_>>())
            };
            let keys = scene.bodies.par_iter().map(keyed).collect::<Vec<_>>();
            let seamed = keys.iter().any(Option::is_some);
            let origins = iter::zip(&scene.bodies, &keys)
                .filter_map(|(prepared, keys)| keys.as_ref().map(|keys| (prepared, keys)))
                .flat_map(|(prepared, keys)| iter::zip(keys, &prepared.sources).filter_map(|(&key, &source)| Some(((prepared.body, key?), source?))))
                .collect::<HashMap<_, _>>();
            let planar = if seamed {
                Cow::Owned(Scene {
                    bodies: iter::zip(&scene.bodies, keys)
                        .map(|(prepared, keys)| keys.map_or_else(|| prepared.clone(), |sources| Prepared { body: prepared.body, mesh: Arc::clone(&prepared.mesh), sources, surface: prepared.surface }))
                        .collect(),
                    assembly: Arc::clone(&scene.assembly),
                })
            } else {
                Cow::Borrowed(scene)
            };
            let faced = |seen: &Frame, outline: &Lines| {
                (!cancel::is_cancelled(token)).ok_or(ViewsError::Cancelled)?;
                visible(seen, &planar, outline, *tolerance)
            };
            let outlined = |seen: &Frame| {
                (!cancel::is_cancelled(token)).ok_or(ViewsError::Cancelled)?;
                outline(seen, &planar, *crease, *tolerance).map_err(NEVec::from).and_then(|outlined| faced(seen, &outlined))
            };
            let (sunward, viewed) = join(|| outlined(&light), || if seamed { outlined(frame) } else { faced(frame, lines) });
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
                let projected = Iterator::try_collect::<Vec<_>>(&mut flattened.elements().iter().filter_map(PathEl::end_point).map(|point| {
                    let (near, segment) = ray(&light, normalized * point);
                    line_toi_with_halfspace(Vector::from(anchor.coords), Vector::from(normal.into_inner()), Vector::from(near.coords), Vector::from(segment))
                        .map(|time| clip(frame, &(near + segment * time)))
                        .filter(|homogeneous| homogeneous.iter().all(|coord| coord.is_finite()))
                        .ok_or(linesweeper::Error::Infinity)
                }))?;
                let clipped = [(0, -1.0_f64), (0, 1.0), (1, -1.0), (1, 1.0), (2, -1.0), (2, 1.0)].into_iter().fold(projected, |ring, (axis, sign)| {
                    let margin = |point: &Vector4<f64>| sign.mul_add(point[axis], point.w);
                    ring.iter()
                        .circular_array_windows()
                        .flat_map(|[start, end]| {
                            let [before, after] = [start, end].map(margin);
                            let crossing = || start.lerp(end, before / (before - after));
                            match (before >= 0.0, after >= 0.0) {
                                (true, true) => [Some(*end), None],
                                (true, false) => [Some(crossing()), None],
                                (false, true) => [Some(crossing()), Some(*end)],
                                (false, false) => [None, None],
                            }
                        })
                        .flatten()
                        .collect()
                });
                let points = Iterator::try_collect::<Vec<_>>(&mut clipped.into_iter().map(|point| picture(frame, point).ok_or(linesweeper::Error::Infinity)))?;
                Ok(match &points {
                    [first, rest @ ..] if rest.len() >= 2 => iter::once(PathEl::MoveTo(*first)).chain(rest.iter().copied().map(PathEl::LineTo)).chain(iter::once(PathEl::ClosePath)).collect(),
                    _ => BezPath::new(),
                })
            };
            let noise = f64::EPSILON.sqrt();
            receivers
                .into_par_iter()
                .filter_map(|(Face { body, source: key, normal, region }, anchor)| {
                    let plane = (anchor, normal);
                    match lit.get(&(body, key)).filter(|_| normal.dot(&sun) > noise) {
                        None => Ok(region),
                        Some(sunlit) => Iterator::try_collect::<BezPath>(&mut sunlit.contours.iter().map(|contour| mapped(plane, &contour.path)).flatten_ok())
                            .and_then(|pictured| Region::new(pictured, FillRule::NonZero, *tolerance))
                            .and_then(|pictured| boolean(&region, [&pictured], BinaryOp::Difference, *tolerance)),
                    }
                    .map(|shade| (!shade.contours.is_empty()).then(|| Face { body, source: origins.get(&(body, key)).copied().unwrap_or(key), normal, region: shade }))
                    .map_err(|refusal| ViewsError::Linework { operation: Operation::Region(body), source: refusal })
                    .transpose()
                })
                .collect::<Validated<Vec<_>, _>>()
                .ok()
        },
    )
}
