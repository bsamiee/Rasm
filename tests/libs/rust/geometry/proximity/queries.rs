use core::{assert_matches, iter};
use std::collections::BTreeMap;

use approx::assert_abs_diff_eq;
use itertools::Itertools as _;
use nalgebra::{Isometry3, Point3, Translation3, UnitQuaternion, Vector3};
use parry3d_f64::math::{Pose, Vector};
use parry3d_f64::partitioning::BvhBuildStrategy;
use parry3d_f64::query::{self, Contact};
use parry3d_f64::shape::{SharedShape, TriMeshFlags};
use proptest::collection::vec;
use proptest::prelude::Strategy as _;
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, prop_assert_eq, property_test};
use rasm_proximity::{Assembly, Interference, ProximityError, clashes, containing, project, separations};
use rstest::rstest;
use typed_floats::as_const;
use typed_floats::tf64::PositiveFinite;

use crate::{Failure, Missing};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[expect(clippy::expect_used, reason = "generated triangles have valid fixed connectivity and positive extents")]
pub(crate) fn shape_items() -> impl proptest::strategy::Strategy<Value = Vec<(Isometry3<f64>, SharedShape)>> {
    vec((0_u8..4, -4.0_f64..4.0, -4.0_f64..4.0, -4.0_f64..4.0, -1.5_f64..1.5, 0.3_f64..1.2), 3..=7).prop_map(|specs| {
        specs
            .into_iter()
            .map(|(kind, tx, ty, tz, angle, size)| {
                let pose = Isometry3::from_parts(Translation3::new(tx, ty, tz), UnitQuaternion::from_scaled_axis(Vector3::new(angle, angle * 0.5, 0.0)));
                let shape = match kind {
                    0 => SharedShape::ball(size),
                    1 => SharedShape::cuboid(size, size * 0.8, size * 0.6),
                    2 => SharedShape::capsule_y(size * 0.5, size * 0.4),
                    _ => SharedShape::trimesh(vec![Vector::ZERO, Vector::X * size, Vector::Y * size, Vector::new(size, size, size * 0.2)], vec![[0, 1, 2], [1, 3, 2]]).expect("valid indexed mesh"),
                };
                (pose, shape)
            })
            .collect()
    })
}

#[property_test]
fn bvh_project_and_containing_match_each_unpruned_shape(
    #[strategy = shape_items()] items: Vec<(Isometry3<f64>, SharedShape)>,
    #[strategy = vec((-5.0_f64..5.0, -5.0_f64..5.0, -5.0_f64..5.0), 3..=6)] raw_points: Vec<(f64, f64, f64)>,
    #[strategy = 0.0_f64..5.0] radius: f64,
    #[strategy = proptest::sample::select(vec![BvhBuildStrategy::Binned, BvhBuildStrategy::Ploc])] strategy: BvhBuildStrategy,
) -> Result<(), TestCaseError> {
    let assembly = Assembly::new(strategy, items.clone()).map_err(Failure::from)?;
    let points: Vec<_> =
        raw_points.into_iter().map(|(x, y, z)| Point3::new(x, y, z)).chain(items.iter().map(|(pose, _)| Point3::from(pose.translation.vector) + Vector3::new(0.03, 0.04, 0.05))).collect();
    let tol = PositiveFinite::try_from(radius)?;
    let projections = project(&assembly, &points, None).map_err(Failure::from)?;
    let bounded = project(&assembly, &points, Some(tol)).map_err(Failure::from)?;
    let contents = containing(&assembly, &points, tol)?;

    prop_assert_eq!(projections.len(), points.len());
    prop_assert_eq!(bounded.len(), points.len());
    prop_assert_eq!(contents.len(), points.len());
    points.iter().enumerate().try_for_each(|(idx, &point)| {
        let target = Vector::from(point);
        let all: Vec<_> = items
            .iter()
            .enumerate()
            .map(|(element, (pose, shape))| {
                let pose = Pose::from(*pose);
                let projection = shape.project_point(&pose, target, false);
                (element, projection, projection.point.distance(target), shape.contains_point(&pose, target))
            })
            .collect();
        let min = all.iter().map(|entry| entry.2).fold(f64::INFINITY, f64::min);
        let found = projections[idx].ok_or_else(|| TestCaseError::fail("nonempty assembly projects"))?;
        let (_, closest, nearest_distance, _) = all[found.element];
        prop_assert!((nearest_distance - min).abs() < 1.0e-9, "query {:?} nearest element {}: {} vs {}", point, found.element, nearest_distance, min);
        let signed = match nearest_distance {
            magnitude if closest.is_inside => -magnitude,
            magnitude => magnitude,
        };
        prop_assert!((found.distance - signed).abs() < 1.0e-9, "signed distance {:?}: {:?} vs {}", point, found, signed);
        prop_assert!((found.point - Point3::from(closest.point)).norm() < 1.0e-9, "projection witness {:?}: {:?} vs {:?}", point, found, closest);
        prop_assert_eq!(found.subshape, closest.subshape);
        prop_assert_eq!(bounded[idx].is_some(), min <= radius, "radius {} at {:?}", radius, point);
        bounded[idx].iter().try_for_each(|limited| {
            prop_assert!((limited.distance.abs() - min).abs() < 1.0e-9, "bounded projection {:?}: {:?}", point, limited);
            Ok(())
        })?;
        let expected: Vec<_> = all
            .into_iter()
            .map(|(element, projection, unsigned, inside)| {
                (
                    element,
                    projection,
                    match unsigned {
                        magnitude if inside => -magnitude,
                        magnitude => magnitude,
                    },
                )
            })
            .filter(|(_, _, distance)| *distance <= radius)
            .sorted_by(|lhs, rhs| lhs.2.total_cmp(&rhs.2).then(lhs.0.cmp(&rhs.0)))
            .collect();
        prop_assert_eq!(contents[idx].iter().map(|entry| entry.element).collect::<Vec<_>>(), expected.iter().map(|entry| entry.0).collect::<Vec<_>>());
        iter::zip(&contents[idx], expected).try_for_each(|(got, (_, want, distance))| {
            prop_assert!((got.distance - distance).abs() < 1.0e-9 && (got.point - Point3::from(want.point)).norm() < 1.0e-9, "containing {:?}: {:?} vs {:?}", point, got, want);
            prop_assert_eq!(got.subshape, want.subshape);
            Ok(())
        })
    })
}

#[property_test]
fn bvh_pair_queries_match_unpruned_parry_contacts_and_nearest_distances(
    #[strategy = shape_items()] left: Vec<(Isometry3<f64>, SharedShape)>,
    #[strategy = shape_items()] right: Vec<(Isometry3<f64>, SharedShape)>,
    #[strategy = 0.0_f64..3.0] clearance: f64,
    #[strategy = proptest::bool::ANY] across: bool,
    #[strategy = proptest::bool::ANY] bounded: bool,
    #[strategy = proptest::sample::select(vec![BvhBuildStrategy::Binned, BvhBuildStrategy::Ploc])] strategy: BvhBuildStrategy,
) -> Result<(), TestCaseError> {
    let assembly = Assembly::new(strategy, left.clone()).map_err(Failure::from)?;
    let partner = Assembly::new(strategy, right.clone()).map_err(Failure::from)?;
    let (other, candidates) = across.then_some((&partner, &right)).map_or((None, &left), |(other, items)| (Some(other), items));
    let tol = PositiveFinite::try_from(clearance)?;
    let rule = |left_id, right_id| (left_id + right_id) % 3 != 1;
    let pair_queries = left.iter().enumerate().flat_map(|(left_id, lhs)| {
        candidates.iter().enumerate().filter_map(move |(right_id, rhs)| ((across || left_id != right_id) && rule(left_id, right_id)).then_some((left_id, right_id, lhs, rhs)))
    });
    let contacts = pair_queries
        .clone()
        .filter(|(left_id, right_id, ..)| across || left_id < right_id)
        .map(|(left_id, right_id, (left_pose, left_shape), (right_pose, right_shape))| {
            query::contact(&Pose::from(*left_pose), &**left_shape, &Pose::from(*right_pose), &**right_shape, clearance).map(|contact| ((left_id, right_id), contact))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let expected: BTreeMap<_, _> = contacts.into_iter().filter_map(|(pair, contact)| contact.map(|contact| (pair, contact))).collect();
    let found_clashes = clashes(&assembly, other, tol, rule).map_err(Failure::from)?;
    prop_assert_eq!(found_clashes.iter().map(|clash| (clash.left, clash.right)).sorted().collect::<Vec<_>>(), expected.keys().copied().collect::<Vec<_>>());
    found_clashes.into_iter().try_for_each(|clash| {
        let want = expected[&(clash.left, clash.right)];
        let (points, normal, dist, subshapes) = match clash.interference {
            Interference::Contact { points, normal, dist, subshapes } => Ok((points, normal, dist, subshapes)),
            Interference::Nested { .. } => Err(TestCaseError::fail(format!("expected contact {want:?}, got {clash:?}"))),
        }?;
        let Contact { point1, point2, normal1, dist: distance, subshape1, subshape2, .. } = want;
        prop_assert!((dist - distance).abs() < 1.0e-9, "contact {:?} distance vs {}", clash, distance);
        prop_assert!((points[0] - Point3::from(point1)).norm() < 1.0e-9 && (points[1] - Point3::from(point2)).norm() < 1.0e-9, "contact {:?} witnesses vs {:?}", clash, want);
        prop_assert!((normal - Vector3::from(normal1)).norm() < 1.0e-9, "contact {:?} normal vs {:?}", clash, want);
        prop_assert_eq!(subshapes, [subshape1, subshape2]);
        Ok(())
    })?;
    let distances = pair_queries
        .map(|(left_id, right_id, (left_pose, left_shape), (right_pose, right_shape))| {
            query::distance(&Pose::from(*left_pose), &**left_shape, &Pose::from(*right_pose), &**right_shape).map(|distance| (left_id, (right_id, distance.distance)))
        })
        .collect::<Result<Vec<_>, _>>()?
        .into_iter()
        .into_group_map();
    let minima: BTreeMap<_, _> = distances
        .iter()
        .filter_map(|(&left_id, ds)| {
            let min = ds.iter().map(|entry| entry.1).fold(f64::INFINITY, f64::min);
            (!bounded || min <= clearance).then_some((left_id, min))
        })
        .collect();
    let found_separations = separations(&assembly, other, bounded.then_some(tol), rule).map_err(Failure::from)?;
    prop_assert_eq!(found_separations.iter().map(|clash| clash.left).sorted().collect::<Vec<_>>(), minima.keys().copied().collect::<Vec<_>>());
    found_separations.into_iter().try_for_each(|clash| {
        let actual = distances[&clash.left].iter().find(|distance| distance.0 == clash.right).ok_or_else(|| TestCaseError::fail(format!("rule rejected {clash:?}")))?.1;
        let minimum = minima[&clash.left];
        prop_assert!((actual - minimum).abs() < 1.0e-8, "nearest partner {:?}: {} vs {}", clash, actual, minimum);
        let (dist, points) = match clash.interference {
            Interference::Contact { dist, points, .. } => Ok((dist, points)),
            Interference::Nested { .. } => Err(TestCaseError::fail(format!("expected contact for open or convex shapes, got {clash:?}"))),
        }?;
        prop_assert!((dist.max(0.0) - minimum).abs() < 1.0e-4, "separation {:?}: {} vs {}", clash, dist, minimum);
        prop_assert!(((points[1] - points[0]).norm() - dist.abs()).abs() < 1.0e-4, "contact witness gap {:?}", clash);
        Ok(())
    })
}

#[test]
fn projection_and_containment_refuse_each_nonfinite_query_index() -> Result<(), Failure> {
    let assembly = Assembly::new(BvhBuildStrategy::Binned, [(Isometry3::identity(), SharedShape::ball(1.0))])?;
    let probes = [Point3::new(2.0, 0.0, 0.0), Point3::new(f64::NAN, 0.0, 0.0), Point3::new(0.0, 0.0, 1.0e200)];
    let projection = project(&assembly, &probes, None);
    assert_matches!(projection,Err(errors) if matches!(errors.as_ref(),[ProximityError::NonFinite {indices}] if indices.as_ref()==&[1,2]));
    assert_matches!(containing(&assembly,&probes,as_const!(PositiveFinite, 1.0)),Err(ProximityError::NonFinite{indices}) if indices.as_ref()==&[1,2]);
    Ok(())
}

#[test]
fn project_refuses_only_interior_of_compound() -> Result<(), Failure> {
    let compound = SharedShape::compound(vec![
        (Pose::from(Isometry3::translation(-0.5, 0.0, 0.0)), SharedShape::cuboid(1.0, 1.0, 1.0)),
        (Pose::from(Isometry3::translation(0.5, 0.0, 0.0)), SharedShape::cuboid(1.0, 1.0, 1.0)),
    ]);
    let assembly = Assembly::new(BvhBuildStrategy::Binned, [(Isometry3::identity(), compound)])?;
    let outside = project(&assembly, &[Point3::new(3.0, 0.0, 0.0)], None)?[0].ok_or(Failure::Missing(Missing::OutsideProjection))?;
    assert_eq!(outside.element, 0);
    assert_abs_diff_eq!(outside.distance, 1.5, epsilon = 1.0e-10);
    assert_abs_diff_eq!(outside.point.coords.as_slice(), [1.5, 0.0, 0.0].as_slice(), epsilon = 1.0e-10);
    let inside = project(&assembly, &[Point3::new(3.0, 0.0, 0.0), Point3::new(0.0, 0.0, 0.0)], None);
    assert_matches!(inside, Err(errors) if matches!(errors.as_ref(), [ProximityError::Compound { point: 1, element: 0 }]));
    Ok(())
}

#[rstest]
#[case::inside(0.0, -1.0)]
#[case::surface(1.0, 0.0)]
#[case::outside(3.0, 2.0)]
fn signed_projection_uses_surface_distance(#[case] x: f64, #[case] expected: f64) -> Result<(), Failure> {
    let assembly = Assembly::new(BvhBuildStrategy::Binned, [(Isometry3::identity(), SharedShape::ball(1.0))])?;
    let result = project(&assembly, &[Point3::new(x, 0.0, 0.0)], Some(PositiveFinite::try_from(expected.abs())?))?[0].ok_or(Failure::Missing(Missing::ProjectionAtBound))?;
    assert_eq!(result.element, 0);
    assert_abs_diff_eq!(result.distance, expected, epsilon = 1.0e-12);
    assert_abs_diff_eq!(result.point.coords.norm(), 1.0, epsilon = 1.0e-12);
    let contained = containing(&assembly, &[Point3::new(x, 0.0, 0.0)], PositiveFinite::try_from(expected.abs())?)?;
    assert_matches!(&contained[0], [rasm_proximity::Projection {element: 0, distance, ..}] if (*distance - expected).abs() < 1.0e-12);
    Ok(())
}

#[rstest]
#[case::penetrating(1.5, 0.0, Some(-0.5))]
#[case::tangent(2.0, 0.0, Some(0.0))]
#[case::clearance_boundary(3.0, 1.0, Some(1.0))]
#[case::more_than_clearance(3.25, 1.0, None)]
fn clash_clearance_includes_exact_contact_and_clearance_boundary(#[case] separation: f64, #[case] threshold: f64, #[case] expected: Option<f64>) -> Result<(), Failure> {
    let assembly = Assembly::new(BvhBuildStrategy::Binned, [(Isometry3::identity(), SharedShape::ball(0.5)), (Isometry3::translation(separation, 0.0, 0.0), SharedShape::ball(1.5))])?;
    let found = clashes(&assembly, None, PositiveFinite::try_from(threshold)?, |_, _| true)?;
    match expected {
        Some(expected) => {
            assert_matches!(&found, [rasm_proximity::Clash {left:0,right:1,interference:Interference::Contact {points,dist,normal,..}}]
                if (*dist-expected).abs()<1.0e-12 && (points[0].x-0.5).abs()<1.0e-12 && (points[1].x-(separation-1.5)).abs()<1.0e-12 && (*normal-Vector3::x()).norm()<1.0e-12);
        }
        None => assert_eq!(found, vec![]),
    }
    Ok(())
}

#[test]
fn nested_mesh_shell_returns_interior_witness_without_contact() -> Result<(), Failure> {
    let mesh = SharedShape::trimesh_with_flags(
        vec![Vector::new(0.0, 0.0, 0.0), Vector::new(10.0, 0.0, 0.0), Vector::new(0.0, 10.0, 0.0), Vector::new(0.0, 0.0, 10.0)],
        vec![[0, 2, 1], [0, 1, 3], [0, 3, 2], [1, 2, 3]],
        TriMeshFlags::ORIENTED,
    )?;
    let center = Point3::new(2.0, 2.0, 2.0);
    let assembly = Assembly::new(BvhBuildStrategy::Binned, [(Isometry3::identity(), mesh), (Isometry3::translation(center.x, center.y, center.z), SharedShape::ball(0.5))])?;
    let found = clashes(&assembly, None, as_const!(PositiveFinite, 0.0), |_, _| true)?;
    assert_matches!(&found, [rasm_proximity::Clash { left: 0, right: 1, interference: Interference::Nested { inner: 1, point } }]
        if ((point - center).norm() - 0.5).abs() < 1e-12 && point.x > 0.0 && point.y > 0.0 && point.z > 0.0 && point.coords.sum() < 10.0);
    Ok(())
}

#[rstest]
#[case::inside_aabb(Point3::new(7.0, 7.0, 7.0))]
#[case::outside_aabb(Point3::new(12.0, 13.0, 14.0))]
fn disconnected_clash_reports_enclosed_component_even_when_other_component_is_outside(#[case] outside: Point3<f64>) -> Result<(), Failure> {
    let shell = SharedShape::trimesh_with_flags(vec![Vector::ZERO, Vector::X * 10.0, Vector::Y * 10.0, Vector::Z * 10.0], vec![[0, 2, 1], [0, 1, 3], [0, 3, 2], [1, 2, 3]], TriMeshFlags::ORIENTED)?;
    let center = Point3::new(2.0, 2.0, 2.0);
    let disconnected =
        SharedShape::compound(vec![(Pose::translation(center.x, center.y, center.z), SharedShape::ball(0.5)), (Pose::translation(outside.x, outside.y, outside.z), SharedShape::ball(0.5))]);
    let assembly = Assembly::new(BvhBuildStrategy::Binned, [(Isometry3::identity(), shell), (Isometry3::identity(), disconnected)])?;
    let found = clashes(&assembly, None, as_const!(PositiveFinite, 0.0), |_, _| true)?;
    assert_matches!(&found, [rasm_proximity::Clash {left: 0, right: 1, interference: Interference::Nested {inner: 1, point}}]
        if ((point - center).norm() - 0.5).abs() < 1.0e-12 && point.x > 0.0 && point.y > 0.0 && point.z > 0.0 && point.coords.sum() < 10.0);
    Ok(())
}

#[rstest]
#[case::inside_aabb(Vector::new(7.0, 7.0, 7.0))]
#[case::outside_aabb(Vector::new(12.0, 13.0, 14.0))]
fn disconnected_mesh_clash_reports_enclosed_surface_component(#[case] outside: Vector) -> Result<(), Failure> {
    let faces = [[0, 2, 1], [0, 1, 3], [0, 3, 2], [1, 2, 3]];
    let shell = SharedShape::trimesh_with_flags(vec![Vector::ZERO, Vector::X * 10.0, Vector::Y * 10.0, Vector::Z * 10.0], faces.to_vec(), TriMeshFlags::ORIENTED)?;
    let inside = Vector::splat(2.0);
    let vertices = [inside, outside].into_iter().flat_map(|origin| [Vector::ZERO, Vector::X, Vector::Y, Vector::Z].map(|offset| origin + offset)).collect();
    let indices = [0, 4].into_iter().flat_map(|base| faces.map(|face| face.map(|index| index + base))).collect();
    let disconnected = SharedShape::trimesh_with_flags(vertices, indices, TriMeshFlags::ORIENTED)?;
    let assembly = Assembly::new(BvhBuildStrategy::Binned, [(Isometry3::identity(), shell), (Isometry3::identity(), disconnected)])?;
    let found = clashes(&assembly, None, as_const!(PositiveFinite, 0.0), |_, _| true)?;
    assert_matches!(&found, [rasm_proximity::Clash {left: 0, right: 1, interference: Interference::Nested {inner: 1, point}}]
        if point.coords.iter().all(|coord| *coord >= 2.0 - 1.0e-12) && point.coords.sum() <= 7.0 + 1.0e-12
        && (point.coords.iter().any(|coord| (coord - 2.0).abs() < 1.0e-12) || (point.coords.sum() - 7.0).abs() < 1.0e-12));
    Ok(())
}

#[test]
fn disconnected_clash_does_not_confuse_aabb_containment_with_solid_containment() -> Result<(), Failure> {
    let shell = SharedShape::trimesh_with_flags(vec![Vector::ZERO, Vector::X * 10.0, Vector::Y * 10.0, Vector::Z * 10.0], vec![[0, 2, 1], [0, 1, 3], [0, 3, 2], [1, 2, 3]], TriMeshFlags::ORIENTED)?;
    let disconnected = SharedShape::compound(vec![(Pose::translation(7.0, 7.0, 7.0), SharedShape::ball(0.5)), (Pose::translation(8.0, 2.0, 8.0), SharedShape::ball(0.5))]);
    let assembly = Assembly::new(BvhBuildStrategy::Binned, [(Isometry3::identity(), shell), (Isometry3::identity(), disconnected)])?;
    assert_eq!(clashes(&assembly, None, as_const!(PositiveFinite, 0.0), |_, _| true)?, vec![]);
    Ok(())
}

#[test]
fn separation_keeps_nearest_ball_when_contact_rounds_above_distance() -> Result<(), Failure> {
    let z = 2.768_347_551_435_824;
    let balls = Assembly::new(
        BvhBuildStrategy::Binned,
        [(Isometry3::identity(), SharedShape::ball(0.3)), (Isometry3::identity(), SharedShape::ball(0.3)), (Isometry3::translation(0.0, 0.0, z), SharedShape::ball(0.3))],
    )?;
    let seps = separations(&balls, None, None, |_, _| true)?;
    let from_last = seps.iter().find(|pair| pair.left == 2).ok_or(Failure::Missing(Missing::NearestSeparationOfThirdBall))?;
    assert_matches!(from_last, rasm_proximity::Clash { right: 0 | 1, interference: Interference::Contact { dist, .. }, .. } if (dist - (z - 0.6)).abs() < 1e-12);
    assert_eq!(seps.iter().map(|pair| pair.left).sorted().collect::<Vec<_>>(), vec![0, 1, 2]);
    Ok(())
}
