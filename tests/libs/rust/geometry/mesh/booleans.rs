use approx::assert_abs_diff_eq;
use manifold_rust::types::OpType;
use nalgebra::{Affine3, Isometry3, Translation3, UnitQuaternion, Vector3};
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, property_test};
use rasm_mesh::{Csg, Minkowski, boolean, measure, minkowski, transform};
use rstest::rstest;

use crate::{Failure, make_box};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::sum_unit_and_half(1.0, 0.5, Minkowski::Sum, Some(3.375))]
#[case::sum_asymmetric(2.0, 1.0, Minkowski::Sum, Some(27.0))]
#[case::diff_shrinks(3.0, 1.0, Minkowski::Difference, Some(8.0))]
#[case::diff_vanishes_at_equal(2.0, 2.0, Minkowski::Difference, None)]
#[case::diff_vanishes_when_larger(1.0, 2.0, Minkowski::Difference, None)]
fn minkowski_box_sum_and_difference_match_closed_form(#[case] outer: f64, #[case] tool: f64, #[case] kind: Minkowski, #[case] expected_volume: Option<f64>) -> Result<(), Failure> {
    let first = make_box(0.0, 0.0, 0.0, outer, outer, outer)?;
    let second = make_box(0.0, 0.0, 0.0, tool, tool, tool)?;
    let outcome = minkowski(&first, &second, kind, None, None)?;
    match (outcome, expected_volume) {
        (Some(solid), Some(want)) => assert_abs_diff_eq!(measure(&solid).mass_properties.mass(), want, epsilon = 1e-9),
        (None, None) => {}
        (got, want) => assert_eq!(got.is_some(), want.is_some(), "minkowski presence mismatch"),
    }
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
    let first = make_box(0.0, 0.0, 0.0, 2.0, 2.0, 2.0).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let second = make_box(shift_x, shift_y, shift_z, 2.0, 2.0, 2.0).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;

    let volume_of = |solid: Option<rasm_mesh::Solid>| solid.map_or(0.0, |item| measure(&item).mass_properties.mass());
    let csg_union = Csg::op(OpType::Add, [Csg::leaf(first.clone()), Csg::leaf(second.clone())]);
    let csg_union_rev = Csg::op(OpType::Add, [Csg::leaf(second.clone()), Csg::leaf(first.clone())]);
    let csg_inter = Csg::op(OpType::Intersect, [Csg::leaf(first.clone()), Csg::leaf(second.clone())]);
    let csg_diff = Csg::op(OpType::Subtract, [Csg::leaf(first.clone()), Csg::leaf(second)]);

    let union_ab = boolean(&csg_union, None, None).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let union_ba = boolean(&csg_union_rev, None, None).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let inter_ab = boolean(&csg_inter, None, None).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let diff_ab = boolean(&csg_diff, None, None).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;

    let vol_a = measure(&first).mass_properties.mass();
    let vol_u = volume_of(union_ab.clone());
    let vol_u_rev = volume_of(union_ba);
    let vol_i = volume_of(inter_ab);
    let vol_d = volume_of(diff_ab);

    prop_assert!((vol_u + vol_i - 2.0 * vol_a).abs() < 1e-8, "inclusion-exclusion: {vol_u} + {vol_i} vs {}", 2.0 * vol_a);
    prop_assert!((vol_d + vol_i - vol_a).abs() < 1e-8, "subtract conservation: {vol_d} + {vol_i} vs {vol_a}");
    prop_assert!((vol_u - vol_u_rev).abs() < 1e-8, "union commutativity");

    let pose = Isometry3::from_parts(Translation3::new(3.0, -2.0, 1.5), UnitQuaternion::from_scaled_axis(Vector3::new(rot_x, rot_y, 0.5)));
    let affine = Affine3::from_matrix_unchecked(pose.to_homogeneous());
    let tree_moved = boolean(&csg_union.transform(&affine), None, None)
        .map_err(|err| TestCaseError::fail(format!("{err:?}")))?
        .ok_or_else(|| TestCaseError::fail("transformed union"))?;
    let post_moved = transform(&union_ab.ok_or_else(|| TestCaseError::fail("union"))?, &affine, None)
        .map_err(|err| TestCaseError::fail(format!("{err:?}")))?
        .ok_or_else(|| TestCaseError::fail("post transformed"))?;

    let m_tree = measure(&tree_moved);
    let m_post = measure(&post_moved);
    prop_assert!((m_tree.mass_properties.mass() - m_post.mass_properties.mass()).abs() < 1e-8, "rigid equivariance volume");
    prop_assert!((m_tree.mass_properties.local_com - m_post.mass_properties.local_com).length() < 1e-8, "rigid equivariance com");
    Ok(())
}
