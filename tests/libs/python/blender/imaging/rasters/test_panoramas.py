"""Projections between directions and pictures, views set into them, and the waves of Blender's textures."""

import math
from typing import Final

from expression import NOTHING
from hypothesis import given, strategies
import numpy
import OpenImageIO
import pytest

from rasm.rasters.arithmetic import ARRAYS, gaussian, periodic, WaveProfile
from rasm.rasters.camera.panoramas import (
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
from rasm.rasters.frames import Quad

# --- [VALUES] ---------------------------------------------------------------------------

PROJECTIONS: Final[tuple[Panoramas, ...]] = (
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
BEHIND: Final = Equirectangular(longitude=(3 * math.pi / 4, 5 * math.pi / 4), latitude=(0.0, math.pi / 4))

# --- [TESTS] ----------------------------------------------------------------------------

# --- [PROJECTIONS]


@pytest.mark.parametrize("projection", PROJECTIONS, ids=lambda projection: type(projection).__name__)
@given(azimuth=strategies.floats(min_value=-0.45, max_value=0.45), elevation=strategies.floats(min_value=-0.35, max_value=0.35))
def test_a_projection_finds_the_direction_of_the_place_it_gives(projection: Panoramas, azimuth: float, elevation: float) -> None:
    """Forward rays reach a covered place in every projection, and that place looks along the same unit ray."""
    ray = numpy.array([math.cos(elevation) * math.sin(azimuth)]), numpy.array([math.sin(elevation)]), numpy.array([-math.cos(elevation) * math.cos(azimuth)]), numpy.ones(1)
    numpy.testing.assert_allclose(projection.to_ray(projection.to_image(ray, ARRAYS), ARRAYS), ray, atol=1e-11)


@pytest.mark.parametrize(
    "projection, point, direction",
    [
        (Rectilinear(aspect=1.0, field_of_view=math.pi / 2), (1.0, 0.5), (math.sqrt(0.5), 0.0, -math.sqrt(0.5))),
        (EquiangularCubemapFace(), (0.75, 0.5), (math.sin(math.pi / 8), 0.0, -math.cos(math.pi / 8))),
        (EquiangularCubemapFace(), (1.0, 0.0), (1 / math.sqrt(3), -1 / math.sqrt(3), -1 / math.sqrt(3))),
        (BEHIND, (0.5, 0.0), (0.0, 0.0, 1.0)),
        (BEHIND, (1.0, 1.0), (-0.5, math.sqrt(0.5), 0.5)),
        (Equirectangular(longitude=(0.0, 2.5 * math.pi)), (0.5, 0.5), (-math.sqrt(0.5), 0.0, math.sqrt(0.5))),
        (Equirectangular(longitude=(0.0, 4.0 * math.pi)), (0.5, 0.5), (0.0, 0.0, -1.0)),
    ],
    ids=("perspective-edge", "cube-equal-angles", "cube-corner", "behind", "behind-northeast", "over-a-turn", "two-turns"),
)
def test_known_directions_lie_where_their_projection_puts_them(projection: Panoramas, point: tuple[float, float], direction: tuple[float, float, float]) -> None:
    """X points right, Y up and the camera along -Z."""
    image = numpy.array([point[0]]), numpy.array([point[1]]), numpy.array([0.625])
    ray = numpy.array([direction[0]]), numpy.array([direction[1]]), numpy.array([direction[2]]), image[2]
    numpy.testing.assert_allclose(projection.to_ray(image, ARRAYS), ray, atol=1e-12)
    numpy.testing.assert_allclose(projection.to_image(ray, ARRAYS), image, atol=1e-12)


@pytest.mark.parametrize("turns, across", [(1.25, OpenImageIO.Wrap.Black), (2.0, OpenImageIO.Wrap.Periodic)])
def test_a_sphere_repeats_across_only_where_its_edges_meet(turns: float, across: OpenImageIO.Wrap) -> None:
    """Filters at an edge reach into the other one there, and no picture goes on past a pole."""
    assert Equirectangular(longitude=(0.0, turns * math.tau)).extension == (across, OpenImageIO.Wrap.Clamp)


@pytest.mark.parametrize(
    "projection, ray",
    [
        (Rectilinear(), (0.2, 0.1, 1.0)),
        (Panini(), (0.2, 0.1, 1.0)),
        (EquiangularCubemapFace(), (0.0, 1.25, -1.0)),
        (CentralCylindrical(), (0.0, 1.0, 0.0)),
        (BEHIND, (0.0, 0.0, -1.0)),
        (MirrorBall(), (0.0, 0.0, 1.0)),
        (Stereographic(), (0.0, 0.0, 1.0)),
        (FisheyeEquidistant(field_of_view=math.pi), (0.0, 0.0, 1.0)),
        (FisheyeEquisolid(field_of_view=math.pi), (0.0, 0.0, 1.0)),
    ],
)
def test_a_direction_outside_a_picture_has_no_place_in_it(projection: Panoramas, ray: tuple[float, float, float]) -> None:
    """A ray behind a camera would otherwise land mirrored inside its frame."""
    x, y, z = (numpy.array([component]) for component in ray)
    numpy.testing.assert_array_equal(projection.to_image((x, y, z, numpy.ones(1)), ARRAYS)[2], 0.0)


@pytest.mark.parametrize(
    "projection, s", [(MirrorBall(), 0.0), (FisheyeEquidistant(field_of_view=math.pi), 0.0), (FisheyeEquisolid(field_of_view=math.pi), 0.0), (Panini(field_of_view=math.pi / 2, distance=2.0), 10.0)]
)
def test_a_place_outside_the_image_circle_has_no_direction(projection: Panoramas, s: float) -> None:
    """The corners of a mirror ball or fisheye picture show no part of the world."""
    numpy.testing.assert_array_equal(projection.to_ray((numpy.array([s]), numpy.zeros(1), numpy.ones(1)), ARRAYS)[3], 0.0)


def test_rectilinear_falloff_obeys_cosine_fourth_law() -> None:
    """Chief-ray falloff equals 1 at the optical axis and cos^4(theta) at corners."""
    lens = Rectilinear(aspect=1.0, field_of_view=math.pi / 2.0, shift=(0.1, -0.2))
    numpy.testing.assert_allclose(lens.falloff((numpy.array([0.4, 0.9]), numpy.array([0.7, 1.2]), numpy.ones(2))), [1.0, 1 / 9], atol=1e-12)


# --- [VIEWS]


@pytest.mark.parametrize("source", [Equirectangular(), Panini(field_of_view=math.radians(100.0))], ids=lambda source: type(source).__name__)
def test_an_oriented_view_and_its_panorama_give_back_each_others_places(source: Panoramas) -> None:
    """Corners edited in a view return to the picture they came from, which counts from its edge or its middle."""
    view = PanoramaView(source=source, view=Rectilinear(aspect=1.5, field_of_view=math.radians(60.0)), heading=0.3, elevation=-0.15, roll=0.2)
    samples = numpy.array([[0.3, 0.4, 1.0], [0.7, 0.6, 1.0], [0.5, 0.5, 1.0]])
    numpy.testing.assert_allclose(view.to_view(view.to_panorama(samples)), samples, atol=1e-11)


def test_panorama_frames_quads_at_requested_share() -> None:
    """A framed quad fills its share of the view, and one that no ray reaches frames nothing."""
    quad = Quad(corners=((0.42, 0.62), (0.58, 0.60), (0.59, 0.44), (0.43, 0.45)))
    (framed,) = PanoramaView(view=Rectilinear(aspect=1.5)).framing(quad, 0.75).to_list()
    projected = framed.to_view(quad.samples)
    numpy.testing.assert_array_equal(projected[:, 2], 1.0)
    assert numpy.ptp(projected[:, :2], axis=0).max() == pytest.approx(0.75, abs=1e-6)
    assert PanoramaView(source=MirrorBall()).framing(Quad(), 0.8) is NOTHING


# --- [COORDINATES]


def test_folded_exhibits_dihedral_symmetry_and_scales_radius_by_inverse_zoom() -> None:
    """Six mirrors show twelve copies of the wedge that opens at the angle."""
    mirrors, angle, wedge = 6, 0.2, math.pi / 6
    theta = angle + (2 * numpy.arange(mirrors)[:, None] + numpy.array([-0.3, 0.3])) * wedge
    x, y = folded(1.8 * numpy.cos(theta), 1.8 * numpy.sin(theta), mirrors=mirrors, angle=angle, zoom=2.5, ns=ARRAYS)
    numpy.testing.assert_allclose(numpy.hypot(x, y), 1.8 / 2.5, atol=1e-12)
    numpy.testing.assert_allclose(numpy.arctan2(y, x), angle + 0.3 * wedge, atol=1e-12)


@given(s=strategies.floats(min_value=1e-4, max_value=1.0 - 1e-4), t=strategies.floats(min_value=1e-4, max_value=1.0 - 1e-4))
def test_polar_transforms_invert_each_other_on_inscribed_disc(s: float, t: float) -> None:
    """A strip wrapped around a disc unwraps to itself."""
    point = numpy.array([s]), numpy.array([t]), numpy.array([1.0])
    numpy.testing.assert_allclose(to_polar(from_polar(point, ARRAYS), ARRAYS), point, atol=1e-12)


# --- [ARITHMETIC]


@pytest.mark.parametrize("profile, expected", [("SIN", [0.0, 0.5, 1.0, 0.5]), ("SAW", [0.0, 0.25, 0.5, 0.75]), ("TRI", [0.0, 0.5, 1.0, 0.5])])
def test_a_wave_has_the_quarters_of_blenders_wave_texture(profile: WaveProfile, expected: list[float]) -> None:
    """Every whole cycle repeats them, those before zero too."""
    quarters = numpy.array([0.0, 0.25, 0.5, 0.75]) + numpy.array([0.0, 3.0, -2.0])[:, None]
    numpy.testing.assert_allclose(periodic(profile, quarters, ARRAYS), numpy.tile(expected, (3, 1)), atol=1e-12)


def test_normal_draws_stay_finite_at_both_ends_of_white_noise() -> None:
    """Blender's White Noise gives 0 and 1 as well, whose logarithm would spread infinities over a picture."""
    assert numpy.isfinite(gaussian(numpy.array([0.0, 1.0]), numpy.array([0.25, 0.5]), ARRAYS)).all()
