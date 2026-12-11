use approx::assert_abs_diff_eq;
use manifold_rust::types::OpType;
use nalgebra::{Affine3, Isometry3, Point3, Translation3, UnitQuaternion, Vector3};
use parry3d_f64::math::Vector;
use proptest::{prop_assert, property_test};
use rasm_mesh::{Csg, Minkowski, boolean, measure, minkowski, transform};
use rstest::rstest;

use crate::fixtures::{Failure, Missing, make_box};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::sum_unit_and_half(1.0, 0.5, Minkowski::Sum, Some(3.375))]
#[case::diff_shrinks(3.0, 1.0, Minkowski::Difference, Some(8.0))]
#[case::diff_vanishes_at_equal(2.0, 2.0, Minkowski::Difference, None)]
#[case::diff_vanishes_when_larger(1.0, 2.0, Minkowski::Difference, None)]
fn minkowski_box_sum_and_difference_match_closed_form(#[case] outer: f64, #[case] tool: f64, #[case] kind: Minkowski, #[case] expected_volume: Option<f64>) -> Result<(), Failure> {
    let first = make_box(0.0, 0.0, 0.0, outer, outer, outer)?;
    let second = make_box(0.0, 0.0, 0.0, tool, tool, tool)?;
    let outcome = minkowski(&first, &second, kind, None, None)?;
    match (outcome, expected_volume) {
        (Some(solid), Some(want)) => {
            assert_abs_diff_eq!(measure(&solid).mass_properties.mass(), want, epsilon = 1.0e-9);
        }
        (None, None) => {}
        (got, want) => assert_eq!(got.is_some(), want.is_some(), "minkowski presence mismatch"),
    }
    Ok(())
}

#[rstest]
#[case::disjoint_union(3.0, OpType::Add, 9.0)]
#[case::disjoint_intersection(3.0, OpType::Intersect, 0.0)]
#[case::disjoint_difference(3.0, OpType::Subtract, 8.0)]
#[case::touching_union(2.0, OpType::Add, 9.0)]
#[case::touching_intersection(2.0, OpType::Intersect, 0.0)]
#[case::touching_difference(2.0, OpType::Subtract, 8.0)]
#[case::partial_union(1.5, OpType::Add, 8.5)]
#[case::partial_intersection(1.5, OpType::Intersect, 0.5)]
#[case::partial_difference(1.5, OpType::Subtract, 7.5)]
#[case::contained_union(0.5, OpType::Add, 8.0)]
#[case::contained_intersection(0.5, OpType::Intersect, 1.0)]
#[case::contained_difference(0.5, OpType::Subtract, 7.0)]
fn boolean_matches_box_partition_volumes(#[case] shift: f64, #[case] operation: OpType, #[case] expected: f64) -> Result<(), Failure> {
    let first = make_box(0.0, 0.0, 0.0, 2.0, 2.0, 2.0)?;
    let second = make_box(shift, 0.5, 0.5, 1.0, 1.0, 1.0)?;
    let result = boolean(&Csg::op(operation, [Csg::leaf(first), Csg::leaf(second)]), None, None)?;
    assert_eq!(result.is_some(), expected > 0.0, "boolean {operation:?} at shift {shift}");
    assert_abs_diff_eq!(result.map_or(0.0, |solid| measure(&solid).mass_properties.mass()), expected, epsilon = 1.0e-9);
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(32))]
fn boolean_satisfies_inclusion_exclusion_commutativity_and_rigid_equivariance(
    #[strategy = 0.2_f64..1.8] shift_x: f64,
    #[strategy = 0.2_f64..1.8] shift_y: f64,
    #[strategy = 0.2_f64..1.8] shift_z: f64,
    #[strategy = -2.0_f64..2.0] rot_x: f64,
    #[strategy = -2.0_f64..2.0] rot_y: f64,
) -> Result<(), TestCaseError> {
    let first = make_box(0.0, 0.0, 0.0, 2.0, 2.0, 2.0)?;
    let second = make_box(shift_x, shift_y, shift_z, 2.0, 2.0, 2.0)?;

    let volume_of = |solid: Option<rasm_mesh::Solid>| solid.map_or(0.0, |item| measure(&item).mass_properties.mass());
    let csg_union = Csg::op(OpType::Add, [Csg::leaf(first.clone()), Csg::leaf(second.clone())]);
    let csg_union_rev = Csg::op(OpType::Add, [Csg::leaf(second.clone()), Csg::leaf(first.clone())]);
    let csg_inter = Csg::op(OpType::Intersect, [Csg::leaf(first.clone()), Csg::leaf(second.clone())]);
    let csg_diff = Csg::op(OpType::Subtract, [Csg::leaf(first), Csg::leaf(second)]);

    let union_ab = boolean(&csg_union, None, None)?;
    let union_ba = boolean(&csg_union_rev, None, None)?;
    let inter_ab = boolean(&csg_inter, None, None)?;
    let diff_ab = boolean(&csg_diff, None, None)?;

    let vol_u = volume_of(union_ab.clone());
    let vol_u_rev = volume_of(union_ba);
    let vol_i = volume_of(inter_ab);
    let vol_d = volume_of(diff_ab);

    let overlap = (2.0 - shift_x) * (2.0 - shift_y) * (2.0 - shift_z);
    prop_assert!((vol_i - overlap).abs() < 1.0e-8, "analytical box intersection: {vol_i} vs {overlap}");
    let sum_boxes = 16.0;
    prop_assert!((vol_u + vol_i - sum_boxes).abs() < 1.0e-8, "inclusion-exclusion: {vol_u} + {vol_i} vs {sum_boxes}");
    prop_assert!((vol_d + vol_i - 8.0).abs() < 1.0e-8, "subtract conservation: {vol_d} + {vol_i} vs 8.0");
    prop_assert!((vol_u - vol_u_rev).abs() < 1.0e-8, "union commutativity");

    let pose = Isometry3::from_parts(Translation3::new(3.0, -2.0, 1.5), UnitQuaternion::from_scaled_axis(Vector3::new(rot_x, rot_y, 0.5)));
    let affine = Affine3::from_matrix_unchecked(pose.to_homogeneous());
    let tree_moved = boolean(&csg_union.transform(&affine), None, None)?.ok_or(Failure::Missing(Missing::TransformedUnion))?;
    let post_moved = transform(&union_ab.ok_or(Failure::Missing(Missing::Union))?, &affine, None)?.ok_or(Failure::Missing(Missing::PostTransformed))?;

    let m_tree = measure(&tree_moved);
    let m_post = measure(&post_moved);
    let center = pose.transform_point(&Point3::new(1.0 + shift_x / 2.0, 1.0 + shift_y / 2.0, 1.0 + shift_z / 2.0));
    prop_assert!((m_tree.mass_properties.mass() - (16.0 - overlap)).abs() < 1.0e-8, "rigid union volume");
    prop_assert!((m_tree.mass_properties.local_com - Vector::from(center.coords)).length() < 1.0e-8, "rigid union centroid");
    prop_assert!((m_tree.mass_properties.mass() - m_post.mass_properties.mass()).abs() < 1.0e-8, "rigid equivariance volume");
    prop_assert!((m_tree.mass_properties.local_com - m_post.mass_properties.local_com).length() < 1.0e-8, "rigid equivariance com");
    Ok(())
}
