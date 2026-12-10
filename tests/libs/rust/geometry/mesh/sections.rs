use core::f64::consts::{FRAC_PI_4, SQRT_2};
use std::borrow::Cow;

use approx::assert_abs_diff_eq;
use nalgebra::{Isometry3, Point2, Translation3, UnitQuaternion, Vector3};
use parry3d_f64::query::SplitResult;
use proptest::test_runner::TestCaseError;
use proptest::{prop_assert, property_test};
use rasm_mesh::{Contour, contours, export, measure, segments, split, trim};

use crate::{Failure, make_box};

// --- [OPERATIONS] ----------------------------------------------------------------------

fn polygon_area(ring: &[Point2<f64>]) -> f64 {
    let count = ring.len();
    (0..count)
        .map(|index| {
            let current = ring[index];
            let next = ring[(index + 1) % count];
            current.x.mul_add(next.y, -(next.x * current.y))
        })
        .sum::<f64>()
        .abs()
        * 0.5
}

#[test]
fn trim_borrows_behind_returns_none_ahead_and_tags_cap_on_cut() -> Result<(), Failure> {
    let cube = make_box(0.0, 0.0, 0.0, 1.0, 1.0, 1.0)?;

    let behind = Isometry3::translation(0.0, 0.0, -0.5);
    let kept = trim(&cube, &behind, None)?.ok_or(Failure::Missing("behind trim"))?;
    assert!(matches!(kept.solid, Cow::Borrowed(_)), "solid completely above plane is borrowed");
    assert_eq!(kept.cap, None);

    let ahead = Isometry3::translation(0.0, 0.0, 1.5);
    assert!(trim(&cube, &ahead, None)?.is_none(), "solid completely below plane returns None");

    let mid = Isometry3::translation(0.0, 0.0, 0.3);
    let cut = trim(&cube, &mid, None)?.ok_or(Failure::Missing("mid trim"))?;
    assert!(matches!(cut.solid, Cow::Owned(_)), "trimmed solid is owned");
    let cap_id = cut.cap.ok_or(Failure::Missing("cap id"))?;
    assert_abs_diff_eq!(measure(&cut.solid).mass_properties.mass(), 0.7, epsilon = 1e-10);
    let (_, sources) = export(&cut.solid)?;
    assert!(sources.iter().any(|source| source.original == Some(cap_id)), "exported mesh contains cap faces");
    Ok(())
}

#[property_test(config = proptest::test_runner::Config::with_cases(32))]
fn complementary_plane_trims_conserve_solid_volume(
    #[strategy = -0.8_f64..0.8] offset: f64,
    #[strategy = -1.5_f64..1.5] tilt_x: f64,
    #[strategy = -1.5_f64..1.5] tilt_y: f64,
) -> Result<(), TestCaseError> {
    let cube = make_box(-1.0, -1.0, -1.0, 2.0, 2.0, 2.0).map_err(|err| TestCaseError::fail(format!("{err:?}")))?;
    let rotation = UnitQuaternion::from_scaled_axis(Vector3::new(tilt_x, tilt_y, 0.0));
    let normal = rotation * Vector3::z();
    let origin = Translation3::from(normal * offset);
    let positive_plane = Isometry3::from_parts(origin, rotation);
    let flipped = rotation * UnitQuaternion::from_axis_angle(&Vector3::x_axis(), core::f64::consts::PI);
    let negative_plane = Isometry3::from_parts(origin, flipped);

    let vol_pos = trim(&cube, &positive_plane, None)
        .map_err(|err| TestCaseError::fail(format!("{err:?}")))?
        .map_or(0.0, |part| measure(&part.solid).mass_properties.mass());
    let vol_neg = trim(&cube, &negative_plane, None)
        .map_err(|err| TestCaseError::fail(format!("{err:?}")))?
        .map_or(0.0, |part| measure(&part.solid).mass_properties.mass());

    prop_assert!((vol_pos + vol_neg - 8.0).abs() < 1e-8, "trim conservation: {vol_pos} + {vol_neg} vs 8.0");
    Ok(())
}

#[test]
fn contours_section_and_tilted_silhouette_match_exact_areas_and_mesh_sections() -> Result<(), Failure> {
    let block = make_box(0.0, 0.0, 0.0, 2.0, 3.0, 1.0)?;
    let identity = Isometry3::identity();
    let results = contours(&block, &identity, [Contour::Section { height: 0.5 }]);
    assert_eq!(results.len(), 1);
    let section_area: f64 = results[0].iter().flat_map(|poly| poly.first()).map(|ring| polygon_area(ring)).sum();
    assert_abs_diff_eq!(section_area, 6.0, epsilon = 1e-10);

    let unit = make_box(0.0, 0.0, 0.0, 1.0, 1.0, 1.0)?;
    let tilted = Isometry3::from_parts(Translation3::identity(), UnitQuaternion::from_axis_angle(&Vector3::x_axis(), FRAC_PI_4));
    let projected = contours(&unit, &tilted, [Contour::Silhouette]);
    let silhouette_area: f64 = projected[0].iter().flat_map(|poly| poly.first()).map(|ring| polygon_area(ring)).sum();
    assert_abs_diff_eq!(silhouette_area, SQRT_2, epsilon = 1e-9);

    let (trimesh, _) = export(&unit)?;
    let cut_plane = Isometry3::translation(0.0, 0.0, 0.5);
    let segs = segments(&trimesh, &cut_plane, None);
    let perimeter: f64 = segs.iter().map(|[start, end]| (end - start).norm()).sum();
    assert_abs_diff_eq!(perimeter, 4.0, epsilon = 1e-9);
    assert!(matches!(split(&trimesh, &cut_plane, None), SplitResult::Pair(_, _)));
    Ok(())
}
