"""All eight panorama projections, cameras, oriented views, dihedral folds, polar maps, and wave arithmetic."""

import math

from expression import NOTHING
from hypothesis import given, settings, strategies
import numpy as np
import pytest
from scipy.spatial.transform import RigidTransform, Rotation

from rasm_imaging import (
    Camera,
    CentralCylindrical,
    Equirectangular,
    FisheyeEquidistant,
    FisheyeEquisolid,
    folded,
    from_polar,
    gaussian,
    MirrorBall,
    Panini,
    Panoramas,
    PanoramaView,
    periodic,
    Quad,
    Rectilinear,
    smoothstep,
    Stereographic,
    to_polar,
    WaveProfile,
)

# --- [CONSTANTS] ------------------------------------------------------------------------

ALL_PANORAMAS: tuple[Panoramas, ...] = (
    Rectilinear(aspect=16.0 / 9.0, field_of_view=math.radians(90.0), shift=(0.08, -0.05)),
    Equirectangular(),
    CentralCylindrical(height_min=-0.8, height_max=1.4),
    MirrorBall(),
    FisheyeEquidistant(field_of_view=math.radians(200.0)),
    FisheyeEquisolid(field_of_view=math.radians(170.0), lens=0.012, sensor=(0.036, 0.024)),
    Stereographic(field_of_view=math.radians(210.0)),
    Panini(field_of_view=math.radians(110.0), distance=1.4, compression=0.35),
)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PANORAMAS]


@pytest.mark.parametrize("projection", ALL_PANORAMAS, ids=lambda p: type(p).__name__)
@settings(max_examples=40)
@given(
    az=strategies.floats(min_value=-0.45, max_value=0.45, allow_nan=False),
    el=strategies.floats(min_value=-0.35, max_value=0.35, allow_nan=False),
)
def test_all_projections_invert_ray_to_image_and_back_to_unit_ray(projection: Panoramas, az: float, el: float) -> None:
    """Every panorama projection round-trips covered forward unit rays to image coordinates and back."""
    ux = math.cos(el) * math.sin(az)
    uy = math.sin(el)
    uz = -math.cos(el) * math.cos(az)
    ray = (np.array([ux]), np.array([uy]), np.array([uz]), np.array([1.0]))
    s, t, cov = projection.to_image(ray, np)
    assert cov[0] == pytest.approx(1.0)
    rx, ry, rz, rcov = projection.to_ray((s, t, cov), np)
    assert rcov[0] == pytest.approx(1.0)
    assert rx[0] * rx[0] + ry[0] * ry[0] + rz[0] * rz[0] == pytest.approx(1.0, abs=1e-12)
    np.testing.assert_allclose([rx[0], ry[0], rz[0]], [ux, uy, uz], atol=1e-11)
    s2, t2, cov2 = projection.to_image((rx, ry, rz, rcov), np)
    np.testing.assert_allclose([s2[0], t2[0], cov2[0]], [s[0], t[0], 1.0], atol=1e-11)


@pytest.mark.parametrize(
    "projection",
    [p for p in ALL_PANORAMAS if not isinstance(p, (MirrorBall, Stereographic))],
    ids=lambda p: type(p).__name__,
)
def test_homogeneous_projections_are_invariant_to_positive_ray_scaling(projection: Panoramas) -> None:
    """Projections defined over unnormalized rays map any positive scalar multiple identically."""
    unit = (np.array([0.2]), np.array([-0.15]), np.array([-0.9682458365518543]), np.array([1.0]))
    scaled = (unit[0] * 3.7, unit[1] * 3.7, unit[2] * 3.7, unit[3])
    np.testing.assert_allclose(projection.to_image(scaled, np), projection.to_image(unit, np), atol=1e-12)


def test_projections_emit_zero_coverage_outside_their_defined_domains() -> None:
    """Behind-camera rays, poles, zero-height cylinders, and outside-circle points yield zero coverage."""
    behind = (np.array([0.0, 0.2]), np.array([0.0, 0.1]), np.array([0.0, 1.0]), np.array([1.0, 1.0]))
    assert np.all(Rectilinear().to_image(behind, np)[2] == 0.0)
    assert np.all(Panini().to_image(behind, np)[2] == 0.0)

    pole = (np.array([0.0]), np.array([1.0]), np.array([0.0]), np.array([1.0]))
    assert CentralCylindrical().to_image(pole, np)[2][0] == 0.0
    forward = (np.array([0.1]), np.array([0.0]), np.array([-1.0]), np.array([1.0]))
    assert CentralCylindrical(height_min=0.5, height_max=0.5).to_image(forward, np)[2][0] == 0.0

    rear = (np.array([0.0]), np.array([0.0]), np.array([1.0]), np.array([1.0]))
    assert MirrorBall().to_image(rear, np)[2][0] == 0.0
    assert MirrorBall().to_ray((np.array([0.0]), np.array([0.0]), np.array([1.0])), np)[3][0] == 0.0
    assert Stereographic().to_image(rear, np)[2][0] == 0.0

    for fisheye in (FisheyeEquidistant(field_of_view=math.pi), FisheyeEquisolid(field_of_view=math.pi)):
        assert fisheye.to_image(rear, np)[2][0] == 0.0
        assert fisheye.to_ray((np.array([0.0]), np.array([0.0]), np.array([1.0])), np)[3][0] == 0.0

    far_panini = Panini(field_of_view=math.radians(90.0), distance=2.0)
    assert far_panini.to_ray((np.array([10.0]), np.array([0.0]), np.array([1.0])), np)[3][0] == 0.0


def test_rectilinear_falloff_obeys_cosine_fourth_law() -> None:
    """Chief-ray falloff equals 1 at the optical axis and cos^4(theta) at corners."""
    lens = Rectilinear(aspect=1.0, field_of_view=math.pi / 2.0, shift=(0.1, -0.2))
    center = (np.array([0.5 - 0.1]), np.array([0.5 + 0.2]), np.array([1.0]))
    assert lens.falloff(center, np)[0] == pytest.approx(1.0, abs=1e-12)
    corner = (np.array([1.0 - 0.1]), np.array([1.0 + 0.2]), np.array([1.0]))
    assert lens.falloff(corner, np)[0] == pytest.approx(1.0 / 9.0, abs=1e-12)


# --- [CAMERAS_AND_VIEWS]


def test_camera_to_screen_and_to_world_roundtrip_and_reject_rear_points() -> None:
    """Arbitrary rigid camera placement round-trips points ahead and masks points behind."""
    pose = RigidTransform.from_components(np.array([3.0, -2.0, 5.0]), Rotation.from_euler("YXZ", [0.4, -0.25, 0.15]))
    camera = Camera(placement=pose, lens=Rectilinear(aspect=1.5, field_of_view=math.radians(70.0), shift=(0.05, -0.03)))
    local_ahead = np.array([[0.4, -0.2, -3.5], [-0.8, 0.6, -7.2]], dtype=np.float64)
    world_ahead = pose.apply(local_ahead)
    screen = camera.to_screen(world_ahead)
    np.testing.assert_array_equal(screen[:, 3], [1.0, 1.0])
    np.testing.assert_allclose(screen[:, 2], [3.5, 7.2], atol=1e-12)
    np.testing.assert_allclose(camera.to_world(screen[:, :3]), world_ahead, atol=1e-12)

    world_behind = pose.apply(np.array([[0.0, 0.0, 2.0], [0.1, 0.2, 0.0]], dtype=np.float64))
    assert np.all(camera.to_screen(world_behind)[:, 3] == 0.0)


@pytest.mark.parametrize("source", [Equirectangular(), Stereographic(field_of_view=math.radians(200.0)), Panini(field_of_view=math.radians(100.0))])
def test_panorama_view_roundtrips_and_frames_quads(source: Panoramas) -> None:
    """Oriented views invert between panorama and view coordinates and frame target quads cleanly."""
    view = PanoramaView(source=source, view=Rectilinear(aspect=1.5, field_of_view=math.radians(60.0)), heading=0.3, elevation=-0.15, roll=0.2)
    samples = np.array([[0.3, 0.4, 1.0], [0.7, 0.6, 1.0], [0.5, 0.5, 1.0]], dtype=np.float64)
    pano = view.to_panorama(samples)
    np.testing.assert_array_equal(pano[:, 2], [1.0, 1.0, 1.0])
    recovered = view.to_view(pano)
    np.testing.assert_allclose(recovered, samples, atol=1e-11)

    quad = Quad(corners=((0.42, 0.62), (0.58, 0.60), (0.59, 0.44), (0.43, 0.45)))
    share = 0.75
    (framed,) = PanoramaView(source=Equirectangular(), view=Rectilinear(aspect=1.5)).framing(quad, share).to_list()
    projected = framed.to_view(quad.samples)
    assert np.all(projected[:, 2] == 1.0)
    span = max(float(np.ptp(projected[:, 0])), float(np.ptp(projected[:, 1])))
    assert span == pytest.approx(share, abs=1e-6)

    degenerate = Quad(corners=((0.5, 0.5), (0.5, 0.5), (0.5, 0.5), (0.5, 0.5)))
    assert PanoramaView(source=Equirectangular()).framing(degenerate, 0.8) is NOTHING
    outside_ball = Quad(corners=((0.0, 1.0), (1.0, 1.0), (1.0, 0.0), (0.0, 0.0)))
    assert PanoramaView(source=MirrorBall()).framing(outside_ball, 0.8) is NOTHING


# --- [FOLDS_POLAR_AND_ARITHMETIC]


def test_folded_exhibits_dihedral_symmetry_and_scales_radius_by_inverse_zoom() -> None:
    """Folding maps any point into the primary wedge and is invariant under mirror rotations."""
    mirrors, angle, zoom = 6, 0.2, 2.5
    wedge = math.pi / mirrors
    r = 1.8
    theta = angle + 0.3 * wedge
    fx0, fy0 = folded(np.array([r * math.cos(theta)]), np.array([r * math.sin(theta)]), mirrors=mirrors, angle=angle, zoom=zoom, ns=np)
    assert math.hypot(fx0[0], fy0[0]) == pytest.approx(r / zoom, abs=1e-12)
    bearing0 = math.atan2(fy0[0], fx0[0])
    assert angle - 1e-12 <= bearing0 <= angle + wedge + 1e-12
    for k in range(1, mirrors):
        rot = theta + k * 2.0 * wedge
        fx, fy = folded(np.array([r * math.cos(rot)]), np.array([r * math.sin(rot)]), mirrors=mirrors, angle=angle, zoom=zoom, ns=np)
        np.testing.assert_allclose([fx[0], fy[0]], [fx0[0], fy0[0]], atol=1e-12)
        ref = 2.0 * angle - theta + k * 2.0 * wedge
        rfx, rfy = folded(np.array([r * math.cos(ref)]), np.array([r * math.sin(ref)]), mirrors=mirrors, angle=angle, zoom=zoom, ns=np)
        np.testing.assert_allclose([rfx[0], rfy[0]], [fx0[0], fy0[0]], atol=1e-12)


@settings(max_examples=40)
@given(
    s=strategies.floats(min_value=1e-4, max_value=1.0 - 1e-4, allow_nan=False),
    t=strategies.floats(min_value=1e-4, max_value=1.0 - 1e-4, allow_nan=False),
)
def test_polar_transforms_invert_each_other_on_inscribed_disc(s: float, t: float) -> None:
    """to_polar and from_polar are exact inverses over the interior of the unit disc."""
    pt = (np.array([s]), np.array([t]), np.array([1.0]))
    unwrapped = from_polar(pt, np)
    recovered = to_polar(unwrapped, np)
    np.testing.assert_allclose([recovered[0][0], recovered[1][0], recovered[2][0]], [s, t, 1.0], atol=1e-12)


@pytest.mark.parametrize(
    "profile, expected",
    [
        ("SIN", [0.0, 0.5, 1.0, 0.5]),
        ("SAW", [0.0, 0.25, 0.5, 0.75]),
        ("TRI", [0.0, 0.5, 1.0, 0.5]),
    ],
)
def test_periodic_profiles_satisfy_periodicity_range_and_quarter_cycle_values(profile: WaveProfile, expected: list[float]) -> None:
    """All three wave profiles stay in [0, 1], match quarter-cycle values, and repeat with period 1."""
    quarters = np.array([0.0, 0.25, 0.5, 0.75], dtype=np.float64)
    np.testing.assert_allclose(periodic(profile, quarters, np), expected, atol=1e-12)
    np.testing.assert_allclose(periodic(profile, quarters + 3.0, np), expected, atol=1e-12)
    np.testing.assert_allclose(periodic(profile, quarters - 2.0, np), expected, atol=1e-12)


def test_gaussian_is_finite_at_zero_and_rotates_with_angle_and_smoothstep_is_symmetric() -> None:
    """Box-Muller stays finite at radius 0 and 1, rotates orthogonally by 1/4 turn, and smoothstep obeys s(1-x)=1-s(x)."""
    gx, gy = gaussian(np.array([0.0, 0.5, 1.0]), np.array([0.0, 0.25, 0.5]), np)
    assert np.all(np.isfinite(gx))
    assert np.all(np.isfinite(gy))
    g1x, g1y = gaussian(np.array([0.37]), np.array([0.15]), np)
    g2x, g2y = gaussian(np.array([0.37]), np.array([0.40]), np)
    np.testing.assert_allclose([g2x[0], g2y[0]], [-g1y[0], g1x[0]], atol=1e-12)

    xs = np.linspace(0.0, 1.0, 21)
    ys = smoothstep(xs)
    assert ys[0] == 0.0
    assert ys[10] == pytest.approx(0.5)
    assert ys[-1] == 1.0
    np.testing.assert_allclose(ys + smoothstep(1.0 - xs), 1.0, atol=1e-12)
    eps = 1e-6
    assert (smoothstep(eps) - smoothstep(0.0)) / eps == pytest.approx(0.0, abs=1e-5)
    assert (smoothstep(1.0) - smoothstep(1.0 - eps)) / eps == pytest.approx(0.0, abs=1e-5)
