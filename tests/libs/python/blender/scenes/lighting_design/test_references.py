"""Scene-linear lighting reference image synthesis, seeded distributions, and preset catalog."""

import math
from pathlib import Path
from typing import Final

from hypothesis import given, strategies
import msgspec
import numpy
import pytest

from rasm.lighting_design.references.photographs import lighting_of
from rasm.lighting_design.references.presets import DISTRIBUTIONS, read_setup, ReferenceDistribution, REFERENCES, write_setup
from rasm.lighting_design.references.setups import Blinds, Dapples, Gel, Highlight, ReferenceLighting, Rim
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

WHITE: Final = Gel(color=(1.0, 1.0, 1.0))

# --- [TESTS] ----------------------------------------------------------------------------

# --- [SEEDS]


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


@given(distribution=strategies.sampled_from(tuple(DISTRIBUTIONS.values())), seed=strategies.integers(0, 2**32 - 1))
def test_changed_ranges_leave_the_other_draws_as_they_fell(distribution: ReferenceDistribution, seed: int) -> None:
    """A narrower level and a tint of the artist's own leave every lamp where the seed put it."""
    before, after = (held.drawn(seed) for held in (distribution, msgspec.structs.replace(distribution, tints=(WHITE,), level=(0.75, 0.75))))
    assert after == msgspec.structs.replace(before, tint=WHITE, level=0.75)


def test_seed_7_puts_its_dapples_where_the_shader_puts_them() -> None:
    """Two spots of the native suite, read off a dark picture at their centers."""
    spots = Dapples(count=2, seed=7, sharpness=8.0, sharpness_spread=0.0, intensity=0.3, intensity_spread=0.5)
    centers = numpy.array(((0.059766471, 0.030157030), (0.896307111, 0.102429986)))
    lit = settled(ReferenceLighting(tint=WHITE, dapples=spots).sample(*centers.T))[..., 0]
    numpy.testing.assert_allclose(lit, (0.3 + 0.5 * 0.629895031, 0.3 + 0.5 * 0.516571641), atol=1e-4)


# --- [PHOTOGRAPHS]


def test_a_warm_lamp_at_the_upper_left_of_a_textured_photograph_is_found() -> None:
    """Fine texture averages out, and the lamp keeps its place, light and color."""
    lamp = Highlight(center=(-0.5, 0.45), sharpness=1.6, intensity=1.1, gel=Gel(color=(1.0, 0.78, 0.5)))
    texture = numpy.where(numpy.add.outer(numpy.arange(160), numpy.arange(240)) % 2, 0.6, 1.4)[..., None]
    found = settled(lighting_of(numpy.asarray(settled(ReferenceLighting(tint=WHITE, level=0.06, highlights=(lamp,)).plane(240, height=160)) * texture, dtype=numpy.float32)))
    assert found.highlights[0].center == pytest.approx(lamp.center, abs=0.12)
    assert found.highlights[0].gel.color == pytest.approx(lamp.gel.color, abs=0.03)
    assert found.highlights[0].intensity == pytest.approx(lamp.intensity, abs=0.15)
    assert found.level == pytest.approx(0.06, abs=0.04)


def test_a_cut_out_picture_is_read_by_the_light_of_what_it_covers() -> None:
    """Coverage multiplied into the light darkens nothing, and an empty half says nothing."""
    plane = numpy.full((32, 48, 4), (0.4, 0.2, 0.1, 0.5), dtype=numpy.float32)
    plane[:, 24:] = 0.0
    found = settled(lighting_of(plane))
    assert (found.level, found.highlights) == (pytest.approx(0.8, abs=1e-3), ())
    assert found.tint.color == pytest.approx((1.0, 0.5, 0.25), abs=1e-3)
    assert len(refused(lighting_of(numpy.zeros_like(plane)), Reason.ABSENT)) == 1


@pytest.mark.parametrize("sun, most", [(4000.0, 9.0), (numpy.inf, numpy.finfo(numpy.float32).max)])
def test_a_sun_is_a_lamp_at_its_place_and_the_rest_of_the_photograph_keeps_its_light(sun: float, most: float) -> None:
    """The sun outweighs all else in the light, half floats keep it as infinity, and a broken pixel is dark."""
    x, y = numpy.meshgrid((2.0 * numpy.arange(240) + 1.0) / 240.0 - 1.0, 1.0 - (2.0 * numpy.arange(160) + 1.0) / 160.0)
    plane = numpy.full((160, 240, 3), 0.2, dtype=numpy.float32)
    plane[numpy.hypot(x + 0.5, y - 0.6) < 0.05], plane[numpy.hypot(x - 0.7, y + 0.6) < 0.01] = sun, numpy.nan
    found = settled(lighting_of(plane, lamps=1))
    (lamp,) = found.highlights
    assert (*lamp.center, found.level) == pytest.approx((-0.5, 0.6, 0.2), abs=0.03)
    assert 7.0 < lamp.intensity * numpy.pi / (4.0 * lamp.sharpness) < most


def test_a_black_photograph_gives_a_setup_without_light() -> None:
    """No cell weighs an unlit picture into a color or a lamp."""
    assert settled(lighting_of(numpy.zeros((8, 12, 3), dtype=numpy.float32))) == ReferenceLighting(tint=WHITE)


# --- [FILES]


@pytest.mark.parametrize("name, wrapped", [("Dusk", False), ("Morning by the window", True)])
def test_a_setup_saved_in_either_host_opens_with_its_name(tmp_path: Path, name: str, *, wrapped: bool) -> None:
    """A preset of the other host keeps its name beside the setup, and a file written here is named for it."""
    lighting = DISTRIBUTIONS["Balanced"].drawn(37)
    path = tmp_path / "Dusk.json"
    settled(write_setup(path, lighting))
    if wrapped:
        path.write_bytes(msgspec.json.encode({"Id": "019b61c0-0000-7000-8000-000000000000", "Name": name, "Value": msgspec.json.decode(path.read_bytes())}))
    assert settled(read_setup(path)) == (name, lighting)


def test_a_setup_written_by_hand_takes_a_gel_and_a_part_by_name(tmp_path: Path) -> None:
    """The stock look under a part supplies what the file leaves out."""
    path = tmp_path / "Hand.json"
    path.write_text('{"tint": "cool", "level": 0.1, "rim": {"base": "edge", "amount": 0.25}}', encoding="utf-8")
    assert settled(read_setup(path))[1] == ReferenceLighting(tint=Gel(color=(0.6, 0.72, 1.0)), level=0.1, rim=Rim(amount=0.25, radius=0.5, falloff=1.4, gel=WHITE))


@pytest.mark.parametrize("text, reason", [('{"tint": "tungsten"}', Reason.ABSENT), ('{"tint": "cool", "brightness": 2}', Reason.INVALID), ("{", Reason.UNREADABLE)])
def test_a_file_no_host_knows_is_refused(tmp_path: Path, text: str, reason: Reason) -> None:
    """An unknown gel, an unknown control and broken text each say what is wrong."""
    path = tmp_path / "Odd.json"
    path.write_text(text, encoding="utf-8")
    assert len(refused(read_setup(path), reason)) == 1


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
    image = ReferenceLighting(tint=WHITE, level=0.0, highlights=(Highlight(center=(0.0, 0.0), sharpness=2.0, intensity=1.5, gel=Gel(color=(1.0, 0.5, 0.25))),))
    plane = settled(image.plane(9))
    offsets = numpy.arange(-4, 5, dtype=numpy.float64) / 9.0
    radius = numpy.hypot.outer(offsets, offsets)
    expected = 1.5 * numpy.exp(-8.0 * numpy.square(radius))
    numpy.testing.assert_allclose(plane, expected[..., None] * (1.0, 0.5, 0.25), rtol=1e-6)


def test_gradient_ramps_positively_and_clamps_negative_values_at_zero() -> None:
    """Positive X ramps left-to-right, positive Y ramps bottom-to-top, and negative gradients clamp at zero."""
    horizontal = settled(ReferenceLighting(tint=WHITE, level=0.0, gradient=(1.0, 0.0)).plane(8))
    vertical = settled(ReferenceLighting(tint=WHITE, level=0.0, gradient=(0.0, 1.0)).plane(8))
    negative = settled(ReferenceLighting(tint=WHITE, level=0.2, gradient=(-1.0, -1.0)).plane(8))
    assert numpy.all(numpy.diff(horizontal[0, :, 0]) > 0.0)
    assert numpy.all(numpy.diff(vertical[:, 0, 0]) < 0.0)
    assert numpy.allclose(negative, 0.2, atol=1e-6)


def test_dapple_is_identity_at_zero_count_and_deterministic_by_seed() -> None:
    """Zero dapple spots add nothing, while positive spots depend deterministically on seed and strictly add light."""
    spots = Dapples(count=8, seed=5, sharpness=8.0, sharpness_spread=14.0, intensity=0.3, intensity_spread=0.5)
    base = settled(ReferenceLighting(tint=WHITE, level=0.1).plane(12))
    empty = settled(ReferenceLighting(tint=WHITE, level=0.1, dapples=msgspec.structs.replace(spots, count=0)).plane(12))
    first = settled(ReferenceLighting(tint=WHITE, level=0.1, dapples=msgspec.structs.replace(spots, seed=5)).plane(12))
    again = settled(ReferenceLighting(tint=WHITE, level=0.1, dapples=msgspec.structs.replace(spots, seed=5)).plane(12))
    other = settled(ReferenceLighting(tint=WHITE, level=0.1, dapples=msgspec.structs.replace(spots, seed=6)).plane(12))
    assert numpy.array_equal(empty, base)
    assert numpy.array_equal(first, again)
    assert not numpy.array_equal(first, other)
    assert numpy.all(first >= base)
    assert float(first.max()) > float(base.max())


def test_blinds_modulate_rows_between_shade_and_unity() -> None:
    """Blinds with shade=1 are identity, while shade=0.25 scales shaded rows to exactly 0.25 of unshaded rows."""
    base = settled(ReferenceLighting(tint=WHITE, level=0.8).plane(16))
    transparent = settled(ReferenceLighting(tint=WHITE, level=0.8, blinds=Blinds(slats=4.0, shade=1.0)).plane(16))
    shaded = settled(ReferenceLighting(tint=WHITE, level=0.8, blinds=Blinds(slats=4.0, shade=0.25)).plane(16))
    assert numpy.allclose(transparent, base, atol=1e-6)
    unique_rows = {round(float(value), 4) for value in shaded[:, 0, 0]}
    assert unique_rows == {0.2, 0.8}


def test_rim_and_vignette_follow_radial_reach_boundaries() -> None:
    """Rim adds zero inside radius and rises toward corners; vignette=1 darkens outer corners while leaving center near 1."""
    rim_only = settled(ReferenceLighting(tint=WHITE, level=0.0, rim=Rim(amount=1.0, radius=0.5, falloff=2.0, gel=Gel(color=(1.0, 0.5, 0.0)))).plane(9))
    assert float(rim_only[4, 4, 0]) == 0.0
    corner_reach = math.hypot(8.0 / 9.0, 8.0 / 9.0)
    expected_corner = (corner_reach - 0.5) ** 2
    assert float(rim_only[0, 0, 0]) == pytest.approx(expected_corner, rel=1e-5)
    assert float(rim_only[0, 0, 1]) == pytest.approx(0.5 * expected_corner, rel=1e-5)

    vignetted = settled(ReferenceLighting(tint=WHITE, level=1.0, vignette=1.0).plane(9))
    assert float(vignetted[4, 4, 0]) == pytest.approx(1.0, abs=1e-6)
    assert float(vignetted[0, 0, 0]) == pytest.approx(0.0, abs=1e-6)


@pytest.mark.parametrize(
    "image",
    [
        ReferenceLighting(level=1e308, tint=Gel(color=(10.0, 1.0, 1.0))),
        ReferenceLighting(tint=WHITE, level=0.0, highlights=(Highlight(center=(0.0, 0.0), sharpness=0.0, intensity=1e308, gel=Gel(color=(10.0, 1.0, 1.0))),)),
        ReferenceLighting(tint=WHITE, level=0.0, rim=Rim(amount=1e308, radius=0.0, falloff=1.0, gel=Gel(color=(10.0, 1.0, 1.0)))),
    ],
)
def test_plane_floating_point_overflow_returns_overflow_fault(image: ReferenceLighting) -> None:
    """Floating-point overflow during plane synthesis returns a fault rather than raising or returning inf."""
    assert len(refused(image.plane(8), Reason.OUTSIDE)) == 1


@pytest.mark.parametrize("name, entry", list(REFERENCES.items()))
def test_every_catalog_reference_synthesizes_a_finite_nonnegative_plane(name: str, entry: tuple[object, ReferenceLighting]) -> None:
    """Every catalog preset synthesizes a finite, non-negative, non-zero float32 RGB plane."""
    _, recipe = entry
    plane = settled(recipe.plane(16))
    assert plane.shape == (16, 16, 3), name
    assert plane.dtype == numpy.float32, name
    assert numpy.all(numpy.isfinite(plane)), name
    assert float(plane.min()) >= 0.0, name
    assert float(plane.max()) > 0.0, name
