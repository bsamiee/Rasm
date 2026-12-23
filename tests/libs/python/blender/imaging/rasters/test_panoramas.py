"""Panorama projections, cameras, oriented views, dihedral folds, polar maps, and wave arithmetic."""

import math

from expression import NOTHING
from hypothesis import given, strategies
import numpy
import OpenImageIO
import pytest
from scipy.spatial.transform import RigidTransform, Rotation

from rasm.rasters.geometry.arithmetic import ARRAYS, gaussian, periodic, smoothstep, WaveProfile
from rasm.rasters.geometry.frames import Quad
from rasm.rasters.geometry.panoramas import (
    Camera,
    CentralCylindrical,
    EquiangularCubemapFace,
    Equirectangular,
    FisheyeEquidistant,
    FisheyeEquisolid,
    folded,
    from_polar,
    MirrorBall,
    Panini,
    Panoramas,
    PanoramaView,
    Rectilinear,
    Stereographic,
    to_polar,
)

# --- [VALUES] ---------------------------------------------------------------------------

_PROJECTIONS: tuple[Panoramas, ...] = (
    Rectilinear(aspect=16.0 / 9.0, field_of_view=math.radians(90.0), shift=(0.08, -0.05)),
    Equirectangular(),
    EquiangularCubemapFace(),
    CentralCylindrical(height_min=-0.8, height_max=1.4),
    MirrorBall(),
    FisheyeEquidistant(field_of_view=math.radians(200.0)),
    FisheyeEquisolid(field_of_view=math.radians(170.0), lens=0.012, sensor=(0.036, 0.024)),
    Stereographic(field_of_view=math.radians(210.0)),
    Panini(field_of_view=math.radians(110.0), distance=1.4, compression=0.35),
)

# --- [TESTS] ----------------------------------------------------------------------------

# --- [PROJECTIONS]


@pytest.mark.parametrize("projection", _PROJECTIONS, ids=lambda p: type(p).__name__)
@given(az=strategies.floats(min_value=-0.45, max_value=0.45, allow_nan=False), el=strategies.floats(min_value=-0.35, max_value=0.35, allow_nan=False))
def test_all_projections_invert_ray_to_image_and_back_to_unit_ray(projection: Panoramas, az: float, el: float) -> None:
    """Every panorama projection round-trips covered forward unit rays to image coordinates and back."""
    ray = (numpy.array([math.cos(el) * math.sin(az)]), numpy.array([math.sin(el)]), numpy.array([-math.cos(el) * math.cos(az)]), numpy.ones(1))
    image = projection.to_image(ray, ARRAYS)
    numpy.testing.assert_array_equal(image[2], [1.0])
    numpy.testing.assert_allclose(projection.to_ray(image, ARRAYS), ray, atol=1e-11)


@pytest.mark.parametrize("projection", [p for p in _PROJECTIONS if not isinstance(p, (MirrorBall, Stereographic))], ids=lambda p: type(p).__name__)
def test_homogeneous_projections_are_invariant_to_positive_ray_scaling(projection: Panoramas) -> None:
    """Projections defined over unnormalized rays map any positive scalar multiple identically."""
    unit = (numpy.array([0.2]), numpy.array([-0.15]), numpy.array([-0.9682458365518543]), numpy.array([1.0]))
    scaled = (unit[0] * 3.7, unit[1] * 3.7, unit[2] * 3.7, unit[3])
    numpy.testing.assert_allclose(projection.to_image(scaled, ARRAYS), projection.to_image(unit, ARRAYS), atol=1e-12)


@pytest.mark.parametrize(
    "projection, ray",
    [
        (Rectilinear(), (0.2, 0.1, 1.0, 1.0)),
        (Panini(), (0.2, 0.1, 1.0, 1.0)),
        (Rectilinear(), (0.0, 0.0, 0.0, 1.0)),
        (Panini(), (0.0, 0.0, 0.0, 1.0)),
        (CentralCylindrical(), (0.0, 1.0, 0.0, 1.0)),
        (CentralCylindrical(height_min=0.5, height_max=0.5), (0.1, 0.0, -1.0, 1.0)),
        (MirrorBall(), (0.0, 0.0, 1.0, 1.0)),
        (EquiangularCubemapFace(), (0.0, 0.0, 1.0, 0.5)),
        (EquiangularCubemapFace(), (0.0, 1.25, -1.0, 0.5)),
        (Equirectangular(longitude=(3 * math.pi / 4, 5 * math.pi / 4), latitude=(0.0, math.pi / 4)), (0.0, 0.0, -1.0, 0.5)),
        (Equirectangular(longitude=(3 * math.pi / 4, 5 * math.pi / 4), latitude=(0.0, math.pi / 4)), (0.0, -1.0, 1.0, 0.5)),
        (Stereographic(), (0.0, 0.0, 1.0, 1.0)),
        (FisheyeEquidistant(field_of_view=math.pi), (0.0, 0.0, 1.0, 1.0)),
        (FisheyeEquisolid(field_of_view=math.pi), (0.0, 0.0, 1.0, 1.0)),
    ],
)
def test_invalid_rays_have_no_image_coverage(projection: Panoramas, ray: tuple[float, float, float, float]) -> None:
    """Zero and rear rays, poles, and degenerate cylindrical spans are uncovered."""
    x, y, z, cov = ray
    numpy.testing.assert_array_equal(projection.to_image((numpy.array([x]), numpy.array([y]), numpy.array([z]), numpy.array([cov])), ARRAYS)[2], 0.0)


@pytest.mark.parametrize(
    "projection, s", [(MirrorBall(), 0.0), (FisheyeEquidistant(field_of_view=math.pi), 0.0), (FisheyeEquisolid(field_of_view=math.pi), 0.0), (Panini(field_of_view=math.pi / 2, distance=2.0), 10.0)]
)
def test_invalid_uv_has_no_ray_coverage(projection: Panoramas, s: float) -> None:
    """Image coordinates outside each projection's inverse domain are uncovered."""
    numpy.testing.assert_array_equal(projection.to_ray((numpy.array([s]), numpy.zeros(1), numpy.ones(1)), ARRAYS)[3], 0.0)


@pytest.mark.parametrize(
    "projection, point, direction, wrap",
    [
        pytest.param(EquiangularCubemapFace(), (0.75, 0.5), (math.sin(math.pi / 8), 0.0, -math.cos(math.pi / 8)), (OpenImageIO.Wrap.Black, OpenImageIO.Wrap.Black), id="equal-angle-longitude"),
        pytest.param(EquiangularCubemapFace(), (0.5, 0.25), (0.0, -math.sin(math.pi / 8), -math.cos(math.pi / 8)), (OpenImageIO.Wrap.Black, OpenImageIO.Wrap.Black), id="equal-angle-latitude"),
        pytest.param(EquiangularCubemapFace(), (1.0, 0.0), (1 / math.sqrt(3), -1 / math.sqrt(3), -1 / math.sqrt(3)), (OpenImageIO.Wrap.Black, OpenImageIO.Wrap.Black), id="cube-corner"),
        pytest.param(
            Equirectangular(longitude=(3 * math.pi / 4, 5 * math.pi / 4), latitude=(0.0, math.pi / 4)), (0.5, 0.0), (0.0, 0.0, 1.0), (OpenImageIO.Wrap.Black, OpenImageIO.Wrap.Black), id="antimeridian"
        ),
        pytest.param(
            Equirectangular(longitude=(3 * math.pi / 4, 5 * math.pi / 4), latitude=(0.0, math.pi / 4)),
            (1.0, 1.0),
            (-0.5, math.sqrt(0.5), 0.5),
            (OpenImageIO.Wrap.Black, OpenImageIO.Wrap.Black),
            id="cropped-northeast-corner",
        ),
        pytest.param(
            Equirectangular(longitude=(0.0, 2.5 * math.pi)), (0.5, 0.5), (-math.sqrt(0.5), 0, math.sqrt(0.5)), (OpenImageIO.Wrap.Black, OpenImageIO.Wrap.Clamp), id="unmatched-longitude-edges"
        ),
        pytest.param(Equirectangular(longitude=(0.0, 4.0 * math.pi)), (0.5, 0.5), (0, 0, -1), (OpenImageIO.Wrap.Periodic, OpenImageIO.Wrap.Clamp), id="matching-longitude-edges"),
    ],
)
def test_cube_and_cropped_sphere_project_known_directions(
    projection: Panoramas, point: tuple[float, float], direction: tuple[float, float, float], wrap: tuple[OpenImageIO.Wrap, OpenImageIO.Wrap]
) -> None:
    """Check the orientation of cube faces and the bounds of a spherical crop."""
    image = (numpy.array([point[0]]), numpy.array([point[1]]), numpy.array([0.625]))
    ray = (numpy.array([direction[0]]), numpy.array([direction[1]]), numpy.array([direction[2]]), image[2])
    numpy.testing.assert_allclose(projection.to_ray(image, ARRAYS), ray, atol=1e-12)
    numpy.testing.assert_allclose(projection.to_image(ray, ARRAYS), image, atol=1e-12)
    assert projection.extension == wrap


def test_rectilinear_falloff_obeys_cosine_fourth_law() -> None:
    """Chief-ray falloff equals 1 at the optical axis and cos^4(theta) at corners."""
    lens = Rectilinear(aspect=1.0, field_of_view=math.pi / 2.0, shift=(0.1, -0.2))
    numpy.testing.assert_allclose(lens.falloff((numpy.array([0.4, 0.9]), numpy.array([0.7, 1.2]), numpy.ones(2))), [1.0, 1 / 9], atol=1e-12)


# --- [VIEWS]


def test_camera_to_screen_and_to_world_roundtrip_and_reject_rear_points() -> None:
    """Arbitrary rigid camera placement round-trips points ahead and masks points behind."""
    pose = RigidTransform.from_components(numpy.array([3.0, -2.0, 5.0]), Rotation.from_euler("YXZ", [0.4, -0.25, 0.15]))
    camera = Camera(placement=pose, lens=Rectilinear(aspect=1.5, field_of_view=math.radians(70.0), shift=(0.05, -0.03)))
    local_ahead = numpy.array([[0.4, -0.2, -3.5], [-0.8, 0.6, -7.2]], dtype=numpy.float64)
    world_ahead = pose.apply(local_ahead)
    screen = camera.to_screen(world_ahead)
    numpy.testing.assert_array_equal(screen[:, 3], [1.0, 1.0])
    numpy.testing.assert_allclose(screen[:, 2], [3.5, 7.2], atol=1e-12)
    numpy.testing.assert_allclose(camera.to_world(screen[:, :3]), world_ahead, atol=1e-12)

    world_behind = pose.apply(numpy.array([[0.0, 0.0, 2.0], [0.1, 0.2, 0.0]], dtype=numpy.float64))
    assert numpy.all(camera.to_screen(world_behind)[:, 3] == 0.0)


@pytest.mark.parametrize("source", [Equirectangular(), Stereographic(field_of_view=math.radians(200.0)), Panini(field_of_view=math.radians(100.0))])
def test_panorama_view_roundtrips_across_source_projections(source: Panoramas) -> None:
    """Oriented views invert between panorama and view coordinates and frame target quads cleanly."""
    view = PanoramaView(source=source, view=Rectilinear(aspect=1.5, field_of_view=math.radians(60.0)), heading=0.3, elevation=-0.15, roll=0.2)
    samples = numpy.array([[0.3, 0.4, 1.0], [0.7, 0.6, 1.0], [0.5, 0.5, 1.0]], dtype=numpy.float64)
    pano = view.to_panorama(samples)
    numpy.testing.assert_array_equal(pano[:, 2], [1.0, 1.0, 1.0])
    numpy.testing.assert_allclose(view.to_view(pano), samples, atol=1e-11)


def test_panorama_frames_quads_at_requested_share() -> None:
    """Framing preserves coverage and rejects degenerate or uncovered quads."""
    quad = Quad(corners=((0.42, 0.62), (0.58, 0.60), (0.59, 0.44), (0.43, 0.45)))
    (framed,) = PanoramaView(source=Equirectangular(), view=Rectilinear(aspect=1.5)).framing(quad, 0.75).to_list()
    projected = framed.to_view(quad.samples)
    numpy.testing.assert_array_equal(projected[:, 2], 1.0)
    assert numpy.ptp(projected[:, :2], axis=0).max() == pytest.approx(0.75, abs=1e-6)

    degenerate = Quad(corners=((0.5, 0.5), (0.5, 0.5), (0.5, 0.5), (0.5, 0.5)))
    assert PanoramaView(source=Equirectangular()).framing(degenerate, 0.8) is NOTHING
    outside_ball = Quad(corners=((0.0, 1.0), (1.0, 1.0), (1.0, 0.0), (0.0, 0.0)))
    assert PanoramaView(source=MirrorBall()).framing(outside_ball, 0.8) is NOTHING


# --- [COORDINATES]


def test_folded_exhibits_dihedral_symmetry_and_scales_radius_by_inverse_zoom() -> None:
    """Folding maps any point into the primary wedge and is invariant under mirror rotations."""
    mirrors, angle, zoom = 6, 0.2, 2.5
    wedge = math.pi / mirrors
    r = 1.8
    theta = angle + (2 * numpy.arange(mirrors)[:, None] + numpy.array([-0.3, 0.3])) * wedge
    x, y = folded(r * numpy.cos(theta), r * numpy.sin(theta), mirrors=mirrors, angle=angle, zoom=zoom, ns=ARRAYS)
    numpy.testing.assert_allclose(numpy.hypot(x, y), r / zoom, atol=1e-12)
    numpy.testing.assert_allclose(numpy.arctan2(y, x), angle + 0.3 * wedge, atol=1e-12)


@given(s=strategies.floats(min_value=1e-4, max_value=1.0 - 1e-4, allow_nan=False), t=strategies.floats(min_value=1e-4, max_value=1.0 - 1e-4, allow_nan=False))
def test_polar_transforms_invert_each_other_on_inscribed_disc(s: float, t: float) -> None:
    """to_polar and from_polar are exact inverses over the interior of the unit disc."""
    pt = (numpy.array([s]), numpy.array([t]), numpy.array([1.0]))
    numpy.testing.assert_allclose(to_polar(from_polar(pt, ARRAYS), ARRAYS), pt, atol=1e-12)


# --- [ARITHMETIC]


@pytest.mark.parametrize("profile, expected", [("SIN", [0.0, 0.5, 1.0, 0.5]), ("SAW", [0.0, 0.25, 0.5, 0.75]), ("TRI", [0.0, 0.5, 1.0, 0.5])])
def test_periodic_profiles_satisfy_periodicity_range_and_quarter_cycle_values(profile: WaveProfile, expected: list[float]) -> None:
    """All three wave profiles stay in [0, 1], match quarter-cycle values, and repeat with period 1."""
    quarters = numpy.array([0.0, 0.25, 0.5, 0.75], dtype=numpy.float64)
    numpy.testing.assert_allclose(periodic(profile, quarters + numpy.array([0.0, 3.0, -2.0])[:, None], ARRAYS), numpy.tile(expected, (3, 1)), atol=1e-12)


def test_gaussian_is_finite_at_zero_and_rotates_with_angle_and_smoothstep_is_symmetric() -> None:
    """Box-Muller stays finite at radius 0 and 1, rotates orthogonally by 1/4 turn, and smoothstep obeys s(1-x)=1-s(x)."""
    assert numpy.isfinite(gaussian(numpy.array([0.0, 0.5, 1.0]), numpy.array([0.0, 0.25, 0.5]), ARRAYS)).all()
    gx, gy = gaussian(numpy.array([0.37, 0.37]), numpy.array([0.15, 0.40]), ARRAYS)
    numpy.testing.assert_allclose([gx[1], gy[1]], [-gy[0], gx[0]], atol=1e-12)

    xs = numpy.linspace(0.0, 1.0, 21)
    ys = smoothstep(xs)
    numpy.testing.assert_allclose(ys[[0, 10, -1]], [0.0, 0.5, 1.0], atol=1e-12)
    numpy.testing.assert_allclose(ys + smoothstep(1.0 - xs), 1.0, atol=1e-12)
    eps = 1e-6
    endpoints = smoothstep(numpy.array([[0.0, eps], [1.0 - eps, 1.0]]))
    numpy.testing.assert_allclose(numpy.diff(endpoints, axis=1) / eps, 0.0, atol=1e-5)
