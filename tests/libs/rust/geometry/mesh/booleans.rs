use core::panic::Location;

use approx::assert_abs_diff_eq;
use manifold_rust::types::OpType;
use nalgebra::{Isometry3, Point3, Translation3, UnitQuaternion, Vector3};
use parry3d_f64::bounding_volume::Aabb;
use parry3d_f64::math::Vector;
use proptest::{prop_assert, property_test};
use rasm_mesh::Solid;
use rasm_mesh::csg::{Csg, Minkowski, minkowski};
use rasm_mesh::measures::measure;
use rstest::rstest;

use crate::errors::Failure;
use crate::fixtures::cuboid;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::sum_unit_and_half(1.0, 0.5, Minkowski::Sum)]
#[case::diff_shrinks(3.0, 1.0, Minkowski::Difference)]
#[case::diff_vanishes_at_equal(2.0, 2.0, Minkowski::Difference)]
#[case::diff_vanishes_when_larger(1.0, 2.0, Minkowski::Difference)]
fn minkowski_box_sum_and_difference_match_closed_form(#[case] outer: f64, #[case] tool: f64, #[case] kind: Minkowski) -> Result<(), Failure> {
    let first = cuboid([0.0; 3], [outer; 3])?;
    let second = cuboid([0.0; 3], [tool; 3])?;
    let side = match kind {
        Minkowski::Sum => outer + tool,
        Minkowski::Difference => outer - tool,
    };
    let outcome = minkowski(&first, &second, kind, None, None)?;
    assert_abs_diff_eq!(outcome.as_ref().map(volume), (side > 0.0).then_some(side.powi(3)), epsilon = 1.0e-9);
    Ok(())
}

#[rstest]
#[case::disjoint(3.0)]
#[case::touching(2.0)]
#[case::partial(1.5)]
#[case::contained(0.5)]
fn boolean_matches_box_partition_volumes(#[case] shift: f64, #[values(OpType::Add, OpType::Intersect, OpType::Subtract)] operation: OpType) -> Result<(), Failure> {
    let start = Vector::new(shift, 0.5, 0.5);
    let (first, second) = (Aabb::new(Vector::ZERO, Vector::splat(2.0)), Aabb::new(start, start + Vector::ONE));
    let overlap = first.intersection(&second).as_ref().map_or_default(Aabb::volume);
    let expected = match operation {
        OpType::Add => first.volume() + second.volume() - overlap,
        OpType::Intersect => overlap,
        OpType::Subtract => first.volume() - overlap,
    };
    let operands = [first, second].try_map(|bounds| cuboid(bounds.mins.to_array(), bounds.extents().to_array()).map(Csg::leaf))?;
    let result = Csg::op(operation, operands).evaluate(None, None)?;
    assert_abs_diff_eq!(result.as_ref().map(volume), (expected > 0.0).then_some(expected), epsilon = 1.0e-9);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(32))]
fn boolean_satisfies_inclusion_exclusion_commutativity_and_rigid_equivariance(
    #[strategy = proptest::array::uniform3(0.2_f64..1.8)] shift: [f64; 3],
    #[strategy = proptest::array::uniform2(-2.0_f64..2.0)] rotation: [f64; 2],
) -> Result<(), TestCaseError> {
    let side = 2.0_f64;
    let [first, second] = [[0.0; 3], shift].try_map(|origin| cuboid(origin, [side; 3]).map(Csg::leaf))?;
    let operands = [first.clone(), second.clone()];
    let csg_union = Csg::op(OpType::Add, operands.clone());
    let union_ab = csg_union.evaluate(None, None)?.ok_or(Failure::Missing(Location::caller()))?;
    let vol_u = volume(&union_ab);
    let [vol_u_rev, vol_i, vol_d] = [Csg::op(OpType::Add, [second, first]), Csg::op(OpType::Intersect, operands.clone()), Csg::op(OpType::Subtract, operands)]
        .try_map(|operation| operation.evaluate(None, None).map(|solid| solid.as_ref().map_or_default(volume)))?;

    let overlap = shift.into_iter().map(|offset| side - offset).product::<f64>();
    let box_volume = side.powi(3);
    let sum_boxes = box_volume * 2.0;
    prop_assert!((vol_i - overlap).abs() < 1.0e-8, "analytical box intersection: {vol_i} vs {overlap}");
    prop_assert!((vol_u + vol_i - sum_boxes).abs() < 1.0e-8, "inclusion-exclusion: {vol_u} + {vol_i} vs {sum_boxes}");
    prop_assert!((vol_d + vol_i - box_volume).abs() < 1.0e-8, "subtract conservation: {vol_d} + {vol_i} vs {box_volume}");
    prop_assert!((vol_u - vol_u_rev).abs() < 1.0e-8, "union commutativity");

    let [rx, ry] = rotation;
    let pose = Isometry3::from_parts(Translation3::new(3.0, -2.0, 1.5), UnitQuaternion::from_scaled_axis(Vector3::new(rx, ry, 0.5)));
    let affine = nalgebra::convert(pose);
    let tree_moved = csg_union.transform(&affine).evaluate(None, None)?.ok_or(Failure::Missing(Location::caller()))?;
    let post_moved = union_ab.transform(&affine, None)?.ok_or(Failure::Missing(Location::caller()))?;

    let m_tree = measure(&tree_moved);
    let m_post = measure(&post_moved);
    let center = pose.transform_point(&Point3::from(Vector3::from(shift).add_scalar(side) / 2.0));
    prop_assert!((m_tree.mass_properties.mass() - (sum_boxes - overlap)).abs() < 1.0e-8, "rigid union volume");
    prop_assert!((m_tree.mass_properties.local_com - Vector::from(center.coords)).length() < 1.0e-8, "rigid union centroid");
    prop_assert!((m_tree.mass_properties.mass() - m_post.mass_properties.mass()).abs() < 1.0e-8, "rigid equivariance volume");
    prop_assert!((m_tree.mass_properties.local_com - m_post.mass_properties.local_com).length() < 1.0e-8, "rigid equivariance com");
    Ok(())
}

fn volume(solid: &Solid) -> f64 { measure(solid).mass_properties.mass() }
