use std::collections::{HashMap, HashSet};

use itertools::Itertools as _;
use kurbo::{BezPath, flatten};
use linesweeper::{BinaryOp, FillRule};
use manifold_rust::cancel::{self, CancelToken};
use nalgebra::{Isometry3, Orthographic3, Point3, Translation3, UnitQuaternion, UnitVector3, Vector3, Vector4};
use nonempty_collections::NEVec;
use parry3d_f64::shape::Triangle;
use rasm_mesh::Source;
use rasm_proximity::Assembly;
use rayon::iter::{FromParallelIterator, IndexedParallelIterator as _, IntoParallelIterator as _, IntoParallelRefIterator as _, ParallelIterator as _};
use rayon::join;
use typed_floats::tf64::StrictlyPositiveFinite;
use validated::Validated;

use super::edges::outline;
use super::faces::{Face, visible};
use super::projection::{Clip, ClipRings};
use super::visibility::Lines;
use super::{Frame, Prepared, Projection, Scene, View, ViewError};
use crate::LineworkError;
use crate::regions::{Region, boolean};

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn shadows(view: &View, sun: UnitVector3<f64>, token: Option<&CancelToken>) -> Result<Vec<Face>, NEVec<ViewError>> {
    (!cancel::is_cancelled(token)).ok_or(ViewError::Cancelled)?;
    let View { frame, scene, tolerance, .. } = view;
    let reach = tolerance.get();
    let projected_sun = frame.clip_direction(sun.as_ref());
    let cast = |light: &Frame, region, sunlit: Option<&Region>, plane, incidence| match sunlit {
        None => Ok(region),
        Some(sunlit) => project_region(frame, light, plane, (projected_sun, incidence), sunlit, *tolerance).and_then(|projected| boolean(&region, [&projected], BinaryOp::Difference, *tolerance)),
    };
    let scene_bounds = (!scene.bodies.is_empty()).then(|| Assembly::as_ref(&scene.assembly).root_aabb());
    scene_bounds.map_or_else(
        || Ok(Vec::new()),
        |bounds| {
            let sphere = bounds.bounding_sphere();
            let radius = sphere.radius() + reach;
            let light = Frame::new(
                Isometry3::from_parts(Translation3::from(Vector3::from(sphere.center()) + sun.scale(radius)), UnitQuaternion::face_towards(&sun, &Vector3::ith(sun.iamin(), 1.0))).inverse(),
                Projection::Parallel { volume: Orthographic3::new(-radius, radius, -radius, radius, 0.0, 2.0 * radius), .. },
            )?;

            let seams = split_sources(scene, reach);
            let (sunward, viewed) = join(
                || surfaces(view, &light, None, seams, token, |Face { body, source, region, .. }, _, facet| ((body, source, facet), region)),
                || surfaces(view, frame, seams.is_empty().then_some(view.lines.as_ref()), seams, token, |face, point, facet| (face, point, facet)),
            );
            let (lit, receivers) =
                sunward.map_or_else(Validated::Fail, Validated::Good).map2(viewed.map_or_else(Validated::Fail, Validated::Good), |lit: HashMap<_, _>, receivers: Vec<_>| (lit, receivers)).ok()?;

            let shaded = receivers
                .into_par_iter()
                .filter_map(|(Face { body, source, normal, region }, anchor, facet)| {
                    let incidence = normal.dot(&sun);
                    let sunlit = lit.get(&(body, source, facet)).filter(|_| incidence > f64::EPSILON.sqrt());
                    cast(&light, region, sunlit, (anchor, normal), incidence)
                        .map(|shade| (!shade.contours.is_empty()).then_some(Face { body, source, normal, region: shade }))
                        .map_err(|source| ViewError::Region { body, source })
                        .transpose()
                })
                .collect::<Validated<Vec<_>, _>>();
            (!cancel::is_cancelled(token)).ok_or(ViewError::Cancelled)?;
            shaded.ok()
        },
    )
}

fn surfaces<T, C>(
    view: &View,
    seen: &Frame,
    cached: Option<&Lines>,
    seams: &HashSet<(usize, Source)>,
    token: Option<&CancelToken>,
    emit: impl Fn(Face, Point3<f64>, Option<u32>) -> T + Sync,
) -> Result<C, NEVec<ViewError>>
where
    T: Send,
    C: FromParallelIterator<T>,
{
    (!cancel::is_cancelled(token)).ok_or(ViewError::Cancelled)?;
    let faces = |lines: &Lines| visible(seen, &view.scene, lines, seams, view.tolerance, emit);
    match cached {
        Some(lines) => faces(lines),
        None => faces(&outline(seen, &view.scene, seams, view.crease, view.tolerance)?),
    }
}

fn project_region(
    frame: &Frame,
    light: &Frame,
    (anchor, normal): (Point3<f64>, UnitVector3<f64>),
    (direction, incidence): (Vector4<f64>, f64),
    sunlit: &Region,
    tolerance: StrictlyPositiveFinite,
) -> Result<Region, LineworkError> {
    let mut clipped = ClipRings::default();
    let mut path = BezPath::new();
    let project = |point| {
        let near = light.near(point);
        frame.clip(&near) * incidence - direction * normal.dot(&(near - anchor))
    };
    sunlit.contours.iter().try_for_each(|contour| {
        clipped.append(frame, Clip::Volume, &mut path, |ring| {
            flatten(&contour.path, tolerance.get(), |element| ring.extend(element.end_point().map(project)));
        })
    })?;
    Region::new(path, FillRule::NonZero, tolerance)
}

fn split_sources(scene: &Scene, reach: f64) -> &HashSet<(usize, Source)> {
    scene.seams.get_or_init(|| {
        scene
            .bodies
            .par_iter()
            .enumerate()
            .flat_map_iter(|(index, Prepared { mesh, sources, .. })| {
                mesh.triangles()
                    .zip(sources.as_deref().unwrap_or_default())
                    .filter_map(|(triangle, &source)| Some((source?, triangle)))
                    .into_group_map()
                    .into_iter()
                    .filter_map(move |(source, members)| noncoplanar(&members, reach).then_some((index, source)))
            })
            .collect()
    })
}

fn noncoplanar(members: &[Triangle], reach: f64) -> bool {
    members.iter().max_by(|left, right| left.area().total_cmp(&right.area())).is_some_and(|reference| {
        reference.robust_scaled_normal().try_normalize().is_some_and(|normal| members.iter().flat_map(Triangle::vertices).any(|&vertex| normal.dot(vertex - reference.a).abs() > reach))
    })
}
