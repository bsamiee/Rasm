"""Scene-linear lighting reference image synthesis, seeded distributions, photographs, saved rigs and the pictures of the rig catalog."""

from copy import replace
import math
from pathlib import Path
from typing import Final

from hypothesis import given, strategies
import msgspec
import numpy
from numpy.typing import NDArray
import pytest

from rasm.lighting_design.references import Blinds, Dapples, DISTRIBUTIONS, Gel, Highlight, ReferenceDistribution, ReferenceLighting, Rim
from rasm.lighting_design.rigs.stated import RIGS, StatedRig
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

WHITE: Final = Gel(color=(1.0, 1.0, 1.0))

# --- [TESTS] ----------------------------------------------------------------------------

# --- [SEEDS]


@given(distribution=strategies.sampled_from(tuple(DISTRIBUTIONS.values())), seed=strategies.integers(0, 65535))
def test_reference_seed_reproduces_the_rendered_light(distribution: ReferenceDistribution, seed: int) -> None:
    """The same distribution and seed reproduce a plate even after an independent draw."""
    image = settled(distribution.drawn(seed).plane(8))
    other = settled(distribution.drawn(seed + 1).plane(8))
    numpy.testing.assert_array_equal(image, settled(distribution.drawn(seed).plane(8)))
    assert not numpy.array_equal(image, other)


def test_custom_distribution_controls_only_the_chosen_light_parameters() -> None:
    """A custom daylight recipe can fix tint and exposure without altering highlight placement."""
    recipe, daylight = DISTRIBUTIONS["Balanced"], Gel(color=(0.1, 0.4, 0.8))
    before, after = (held.drawn(42) for held in (recipe, msgspec.structs.replace(recipe, tints=(daylight,), level=(0.75, 0.75))))
    assert after.highlights == before.highlights
    assert after.tint == daylight
    assert after.level == 0.75


def test_seed_37_of_the_balanced_ranges_is_the_setup_every_host_draws() -> None:
    """The numbers stand in the C# suite too."""
    drawn = DISTRIBUTIONS["Balanced"].drawn(37)
    assert drawn.tint.color == (0.3, 0.5, 1.0)
    assert (drawn.level, *drawn.gradient, drawn.vignette) == pytest.approx((0.257373, 0.023215, 0.071378, 0.350685), abs=1e-6)
    assert drawn.rim is not None
    assert drawn.rim.amount == pytest.approx(0.176722, abs=1e-6)
    assert drawn.blinds == Blinds(slats=5.0, shade=0.45)
    assert drawn.dapples == Dapples(count=12, seed=37, sharpness=8.0, sharpness_spread=14.0, intensity=0.3, intensity_spread=0.5)
    assert [lamp.gel.color for lamp in drawn.highlights] == [(0.2, 0.72, 0.72), (1.0, 0.5, 0.2), (0.45, 0.95, 0.5)]
    numpy.testing.assert_allclose(
        [(*lamp.center, lamp.sharpness, lamp.intensity) for lamp in drawn.highlights],
        ((0.092843, -0.44668, 1.999773, 0.856975), (0.59906, 0.426122, 0.819887, 0.563762), (0.28922, -0.570375, 1.802891, 0.705718)),
        atol=1e-6,
    )


def test_seed_7_puts_its_dapples_where_the_shader_puts_them() -> None:
    """Two spots of the native suite, read off a dark picture at their centers."""
    spots = Dapples(count=2, seed=7, sharpness=8.0, sharpness_spread=0.0, intensity=0.3, intensity_spread=0.5)
    centers = numpy.array(((0.059766471, 0.030157030), (0.896307111, 0.102429986)))
    lit = settled(ReferenceLighting(tint=WHITE, dapples=spots).sample(*centers.T))[..., 0]
    numpy.testing.assert_allclose(lit, (0.3 + 0.5 * 0.629895031, 0.3 + 0.5 * 0.516571641), atol=1e-4)


# --- [PICTURES]


@pytest.mark.parametrize(
    "image, size, rgb",
    [
        *((ReferenceLighting(level=0.25, tint=Gel(color=(1.0, 0.5, 0.25))), size, (0.25, 0.125, 0.0625)) for size in (1, 4, 15, 16)),
        (ReferenceLighting(level=0.1, tint=WHITE, highlights=(Highlight(center=(-0.6, 0.6), sharpness=0.0, intensity=0.5, gel=Gel(color=(0.8, 0.4, 0.2))),)), 8, (0.5, 0.3, 0.2)),
    ],
)
def test_uniform_base_and_zero_sharpness_glow_return_contiguous_float32_rgb(image: ReferenceLighting, size: int, rgb: tuple[float, float, float]) -> None:
    """Base intensity and a zero-sharpness additive highlight yield uniform radiance independent of position."""
    plane = settled(image.plane(size))
    assert plane.shape == (size, size, 3)
    assert plane.dtype == numpy.float32
    assert plane.flags.c_contiguous
    numpy.testing.assert_allclose(plane, numpy.broadcast_to(rgb, plane.shape), atol=1e-6)


def test_reference_plane_samples_rectangular_pixel_centers_in_normalized_coordinates() -> None:
    """Both extents contribute to the gradient through their own pixel centers."""
    recipe = ReferenceLighting(tint=WHITE, gradient=(1.0, 2.0))
    plane = settled(recipe.plane(4, height=2))
    expected = numpy.array(((1.625, 1.875, 2.125, 2.375), (0.625, 0.875, 1.125, 1.375)), dtype=numpy.float32)
    numpy.testing.assert_array_equal(plane, numpy.repeat(expected[..., None], 3, axis=-1))
    samples = settled(recipe.sample(numpy.array([0.25, 0.625]), numpy.array([0.0, 1.0])))
    numpy.testing.assert_array_equal(samples, numpy.array([[0.25] * 3, [2.625] * 3], dtype=numpy.float32))


def test_centered_gaussian_highlight_is_radially_symmetric_and_matches_analytic_profile() -> None:
    """A centered highlight is invariant under both axis flips and matches level + intensity * exp(-4 * sharpness * r^2)."""
    image = ReferenceLighting(tint=WHITE, highlights=(Highlight(center=(0.0, 0.0), sharpness=2.0, intensity=1.5, gel=Gel(color=(1.0, 0.5, 0.25))),))
    plane = settled(image.plane(9))
    offsets = numpy.arange(-4, 5, dtype=numpy.float64) / 9.0
    radius = numpy.hypot.outer(offsets, offsets)
    expected = 1.5 * numpy.exp(-8.0 * numpy.square(radius))
    numpy.testing.assert_allclose(plane, expected[..., None] * (1.0, 0.5, 0.25), rtol=1e-6)


def test_gradient_ramps_positively_and_clamps_negative_values_at_zero() -> None:
    """Positive X ramps left-to-right, positive Y ramps bottom-to-top, and negative gradients clamp at zero."""
    horizontal = settled(ReferenceLighting(tint=WHITE, gradient=(1.0, 0.0)).plane(8))
    vertical = settled(ReferenceLighting(tint=WHITE, gradient=(0.0, 1.0)).plane(8))
    negative = settled(ReferenceLighting(tint=WHITE, level=0.2, gradient=(-1.0, -1.0)).plane(8))
    centers = (numpy.arange(8) + 0.5) / 8
    numpy.testing.assert_array_equal(horizontal, numpy.broadcast_to(centers[None, :, None], (8, 8, 3)))
    numpy.testing.assert_array_equal(vertical, numpy.broadcast_to(centers[::-1, None, None], (8, 8, 3)))
    numpy.testing.assert_allclose(negative, 0.2, atol=1e-6)


def test_dapple_is_identity_at_zero_count_and_deterministic_by_seed() -> None:
    """Zero dapple spots add nothing, while positive spots depend deterministically on seed and strictly add light."""

    def lit(*, count: int, seed: int) -> NDArray[numpy.float32]:
        dapples = Dapples(count=count, seed=seed, sharpness=8.0, sharpness_spread=14.0, intensity=0.3, intensity_spread=0.5)
        return settled(ReferenceLighting(tint=WHITE, level=0.1, dapples=dapples).plane(12))

    base, first = settled(ReferenceLighting(tint=WHITE, level=0.1).plane(12)), lit(count=8, seed=5)
    numpy.testing.assert_array_equal(lit(count=0, seed=5), base)
    numpy.testing.assert_array_equal(first, lit(count=8, seed=5))
    assert not numpy.array_equal(first, lit(count=8, seed=6))
    assert numpy.all(first >= base)
    assert float(first.max()) > float(base.max())


def test_blinds_modulate_rows_between_shade_and_unity() -> None:
    """Blinds with shade=1 are identity, while shade=0.25 scales shaded rows to exactly 0.25 of unshaded rows."""
    source = ReferenceLighting(tint=WHITE, level=0.8)
    transparent = settled(replace(source, blinds=Blinds(slats=4.0, shade=1.0)).plane(16))
    shaded = settled(replace(source, blinds=Blinds(slats=4.0, shade=0.25)).plane(16))
    numpy.testing.assert_array_equal(transparent, settled(source.plane(16)))
    rows = numpy.tile((0.2, 0.2, 0.8, 0.8), 4)
    numpy.testing.assert_allclose(shaded, numpy.broadcast_to(rows[:, None, None], (16, 16, 3)), atol=1e-6)


def test_rim_and_vignette_follow_radial_reach_boundaries() -> None:
    """Rim adds zero inside radius and rises toward corners; vignette=1 darkens outer corners while leaving center near 1."""
    rim_only = settled(ReferenceLighting(tint=WHITE, rim=Rim(amount=1.0, radius=0.5, falloff=2.0, gel=Gel(color=(1.0, 0.5, 0.0)))).plane(9))
    numpy.testing.assert_array_equal(rim_only[4, 4], (0.0, 0.0, 0.0))
    corner_reach = math.hypot(8.0 / 9.0, 8.0 / 9.0)
    expected_corner = (corner_reach - 0.5) ** 2
    numpy.testing.assert_allclose(rim_only[0, 0], (expected_corner, 0.5 * expected_corner, 0.0), rtol=1e-5)

    vignetted = settled(ReferenceLighting(tint=WHITE, level=1.0, vignette=1.0).plane(9))
    numpy.testing.assert_allclose(vignetted[4, 4], 1.0, atol=1e-6)
    numpy.testing.assert_allclose(vignetted[0, 0], 0.0, atol=1e-6)


@pytest.mark.parametrize(
    "image",
    [
        ReferenceLighting(level=1e308, tint=Gel(color=(10.0, 1.0, 1.0))),
        ReferenceLighting(tint=WHITE, highlights=(Highlight(center=(0.0, 0.0), sharpness=0.0, intensity=1e308, gel=Gel(color=(10.0, 1.0, 1.0))),)),
        ReferenceLighting(tint=WHITE, rim=Rim(amount=1e308, radius=0.0, falloff=1.0, gel=Gel(color=(10.0, 1.0, 1.0)))),
    ],
)
def test_plane_floating_point_overflow_returns_a_fault(image: ReferenceLighting) -> None:
    """Floating-point overflow during plane synthesis returns a fault rather than raising or returning inf."""
    assert len(refused(image.plane(8), Reason.OUTSIDE)) == 1


@pytest.mark.parametrize("name", RIGS)
def test_every_catalog_rig_synthesizes_a_finite_nonnegative_plane(name: str) -> None:
    """Every catalog rig shows a finite, non-negative float32 RGB plane, dark for the one without light alone."""
    plane = settled(RIGS[name].picture.plane(16))
    assert plane.shape == (16, 16, 3)
    assert plane.dtype == numpy.float32
    assert numpy.all(numpy.isfinite(plane))
    assert float(plane.min()) >= 0.0
    assert (float(plane.max()) > 0.0) == (name != "Unlit")


# --- [PHOTOGRAPHS]


@pytest.mark.parametrize("sun, most", [(4000.0, 9.0), (numpy.inf, numpy.finfo(numpy.float32).max)])
def test_a_sun_is_a_lamp_at_its_place_and_the_rest_of_the_photograph_keeps_its_light(sun: float, most: float) -> None:
    """The sun outweighs all else in the light, half floats keep it as infinity, and a broken pixel is dark."""
    x, y = numpy.meshgrid((2.0 * numpy.arange(240) + 1.0) / 240.0 - 1.0, 1.0 - (2.0 * numpy.arange(160) + 1.0) / 160.0)
    plane = numpy.full((160, 240, 3), 0.2, dtype=numpy.float32)
    plane[numpy.hypot(x + 0.5, y - 0.6) < 0.05], plane[numpy.hypot(x - 0.7, y + 0.6) < 0.01] = sun, numpy.nan
    found = settled(ReferenceLighting.fitted(plane, lamps=1))
    (lamp,) = found.highlights
    assert (*lamp.center, found.level) == pytest.approx((-0.5, 0.6, 0.2), abs=0.03)
    assert 7.0 < lamp.intensity * numpy.pi / (4.0 * lamp.sharpness) < most


def test_a_cut_out_picture_is_read_by_the_light_of_what_it_covers() -> None:
    """Coverage multiplied into the light darkens nothing, an empty half says nothing, and a picture that covers nothing is refused."""
    plane = numpy.full((32, 48, 4), (0.4, 0.2, 0.1, 0.5), dtype=numpy.float32)
    plane[:, 24:] = 0.0
    found = settled(ReferenceLighting.fitted(plane))
    assert found.level == pytest.approx(0.8, abs=1e-3)
    assert not found.highlights
    assert found.tint.color == pytest.approx((1.0, 0.5, 0.25), abs=1e-3)
    refused(ReferenceLighting.fitted(numpy.zeros_like(plane)), Reason.ABSENT)


# --- [FILES]


def test_a_preset_of_another_host_names_itself_and_takes_a_gel_and_a_part_by_name(tmp_path: Path) -> None:
    """The stock look under a part supplies what the file leaves out, and a gel dims no light."""
    path = tmp_path / "Hand.json"
    path.write_text(
        '{"Id": "019b61c0-0000-7000-8000-000000000000", "Name": "Porch at dusk", "Value": {"sky": {"base": "even", "gel": "cool", "level": 0.1}, "rim": {"base": "edge", "amount": 0.25}}}',
        encoding="utf-8",
    )
    name, rig = settled(StatedRig.read(path))
    assert name == "Porch at dusk"
    assert rig.picture.tint.color == pytest.approx((0.6, 0.72, 1.0))
    assert rig.picture.level == pytest.approx(0.1 / (0.2126 * 0.6 + 0.7152 * 0.72 + 0.0722), rel=1e-3)
    assert rig.rim == Rim(amount=0.25, radius=0.5, falloff=1.4, gel=WHITE)
