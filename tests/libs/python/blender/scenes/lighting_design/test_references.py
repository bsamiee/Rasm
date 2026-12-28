"""Scene-linear lighting reference image synthesis, seeded distributions, and preset catalog."""

import math

from hypothesis import given, strategies
import msgspec
import numpy
import pytest

from rasm.lighting_design.errors import LightingReason
from rasm.lighting_design.references.distributions import Distribution
from rasm.lighting_design.references.images import Blinds, Dapple, Highlight, ReferenceImage, Rim
from rasm.lighting_design.references.presets import DISTRIBUTIONS, REFERENCES
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


@given(distribution=strategies.sampled_from(tuple(DISTRIBUTIONS.values())), seed=strategies.integers(0, 65535))
def test_reference_seed_reproduces_the_rendered_light(distribution: Distribution, seed: int) -> None:
    """The same distribution and seed reproduce a plate even after an independent draw."""
    image = settled(ReferenceImage.from_seed(distribution, seed).plane(8))
    other = settled(ReferenceImage.from_seed(distribution, seed + 1).plane(8))
    numpy.testing.assert_array_equal(image, settled(ReferenceImage.from_seed(distribution, seed).plane(8)))
    assert not numpy.array_equal(image, other)


def test_custom_distribution_controls_only_the_chosen_light_parameters() -> None:
    """A custom daylight recipe can fix tint and exposure without altering highlight placement."""
    recipe = DISTRIBUTIONS["Balanced"]
    fixed = msgspec.structs.replace(recipe, tints=((0.1, 0.4, 0.8),), level=(0.75, 0.75))
    before, after = (ReferenceImage.from_seed(value, 42) for value in (recipe, fixed))
    assert after.highlights == before.highlights
    assert after.tint == (0.1, 0.4, 0.8)
    assert after.level == 0.75


@pytest.mark.parametrize(
    "image, size, rgb",
    [
        *((ReferenceImage(level=0.25, tint=(1.0, 0.5, 0.25)), size, (0.25, 0.125, 0.0625)) for size in (1, 4, 15, 16)),
        (ReferenceImage(level=0.1, tint=(1.0, 1.0, 1.0), highlights=(Highlight(center=(-0.6, 0.6), sharpness=0.0, intensity=0.5, color=(0.8, 0.4, 0.2)),)), 8, (0.5, 0.3, 0.2)),
    ],
)
def test_uniform_base_and_zero_sharpness_glow_return_contiguous_float32_rgb(image: ReferenceImage, size: int, rgb: tuple[float, float, float]) -> None:
    """Base intensity and a zero-sharpness additive highlight yield uniform radiance independent of position."""
    plane = settled(image.plane(size))
    assert plane.shape == (size, size, 3)
    assert plane.dtype == numpy.float32
    assert plane.flags.c_contiguous
    numpy.testing.assert_allclose(plane, numpy.broadcast_to(rgb, plane.shape), atol=1e-6)


def test_centered_gaussian_highlight_is_radially_symmetric_and_matches_analytic_profile() -> None:
    """A centered highlight is invariant under both axis flips and matches level + intensity * exp(-4 * sharpness * r^2)."""
    image = ReferenceImage(level=0.0, highlights=(Highlight(center=(0.0, 0.0), sharpness=2.0, intensity=1.5, color=(1.0, 0.5, 0.25)),))
    plane = settled(image.plane(9))
    offsets = numpy.arange(-4, 5, dtype=numpy.float64) / 9.0
    radius = numpy.hypot.outer(offsets, offsets)
    expected = 1.5 * numpy.exp(-8.0 * numpy.square(radius))
    numpy.testing.assert_allclose(plane, expected[..., None] * (1.0, 0.5, 0.25), rtol=1e-6)


def test_gradient_ramps_positively_and_clamps_negative_values_at_zero() -> None:
    """Positive X ramps left-to-right, positive Y ramps bottom-to-top, and negative gradients clamp at zero."""
    horizontal = settled(ReferenceImage(level=0.0, gradient=(1.0, 0.0)).plane(8))
    vertical = settled(ReferenceImage(level=0.0, gradient=(0.0, 1.0)).plane(8))
    negative = settled(ReferenceImage(level=0.2, gradient=(-1.0, -1.0)).plane(8))
    assert numpy.all(numpy.diff(horizontal[0, :, 0]) > 0.0)
    assert numpy.all(numpy.diff(vertical[:, 0, 0]) < 0.0)
    assert numpy.allclose(negative, 0.2, atol=1e-6)


def test_dapple_is_identity_at_zero_count_and_deterministic_by_seed() -> None:
    """Zero dapple spots add nothing, while positive spots depend deterministically on seed and strictly add light."""
    base = settled(ReferenceImage(level=0.1).plane(12))
    empty = settled(ReferenceImage(level=0.1, dapple=Dapple(count=0, seed=5)).plane(12))
    first = settled(ReferenceImage(level=0.1, dapple=Dapple(count=8, seed=5)).plane(12))
    again = settled(ReferenceImage(level=0.1, dapple=Dapple(count=8, seed=5)).plane(12))
    other = settled(ReferenceImage(level=0.1, dapple=Dapple(count=8, seed=6)).plane(12))
    assert numpy.array_equal(empty, base)
    assert numpy.array_equal(first, again)
    assert not numpy.array_equal(first, other)
    assert numpy.all(first >= base)
    assert float(first.max()) > float(base.max())


def test_blinds_modulate_rows_between_shade_and_unity() -> None:
    """Blinds with shade=1 are identity, while shade=0.25 scales shaded rows to exactly 0.25 of unshaded rows."""
    base = settled(ReferenceImage(level=0.8).plane(16))
    transparent = settled(ReferenceImage(level=0.8, blinds=Blinds(cycles=4.0, shade=1.0)).plane(16))
    shaded = settled(ReferenceImage(level=0.8, blinds=Blinds(cycles=4.0, shade=0.25)).plane(16))
    assert numpy.allclose(transparent, base, atol=1e-6)
    unique_rows = {round(float(value), 4) for value in shaded[:, 0, 0]}
    assert unique_rows == {0.2, 0.8}


def test_rim_and_vignette_follow_radial_reach_boundaries() -> None:
    """Rim adds zero inside radius and rises toward corners; vignette=1 darkens outer corners while leaving center near 1."""
    rim_only = settled(ReferenceImage(level=0.0, rim=Rim(amount=1.0, falloff=2.0, color=(1.0, 0.5, 0.0))).plane(9))
    assert float(rim_only[4, 4, 0]) == 0.0
    corner_reach = math.hypot(8.0 / 9.0, 8.0 / 9.0)
    expected_corner = (corner_reach - 0.5) ** 2
    assert float(rim_only[0, 0, 0]) == pytest.approx(expected_corner, rel=1e-5)
    assert float(rim_only[0, 0, 1]) == pytest.approx(0.5 * expected_corner, rel=1e-5)

    vignetted = settled(ReferenceImage(level=1.0, vignette=1.0).plane(9))
    assert float(vignetted[4, 4, 0]) == pytest.approx(1.0, abs=1e-6)
    assert float(vignetted[0, 0, 0]) == pytest.approx(0.0, abs=1e-6)


@pytest.mark.parametrize(
    "image",
    [
        ReferenceImage(level=1e308, tint=(10.0, 1.0, 1.0)),
        ReferenceImage(level=0.0, highlights=(Highlight(sharpness=0.0, intensity=1e308, color=(10.0, 1.0, 1.0)),)),
        ReferenceImage(level=0.0, rim=Rim(amount=1e308, radius=0.0, falloff=1.0, color=(10.0, 1.0, 1.0))),
    ],
)
def test_plane_floating_point_overflow_returns_overflow_fault(image: ReferenceImage) -> None:
    """Floating-point overflow during plane synthesis returns a `LightingReason.OVERFLOW` fault rather than raising or returning inf."""
    assert len(refused(image.plane(8), LightingReason.OVERFLOW)) == 1


@pytest.mark.parametrize("name, entry", list(REFERENCES.items()))
def test_every_catalog_reference_synthesizes_a_finite_nonnegative_plane(name: str, entry: tuple[object, ReferenceImage]) -> None:
    """Every catalog preset synthesizes a finite, non-negative, non-zero float32 RGB plane."""
    _, recipe = entry
    plane = settled(recipe.plane(16))
    assert plane.shape == (16, 16, 3), name
    assert plane.dtype == numpy.float32, name
    assert numpy.all(numpy.isfinite(plane)), name
    assert float(plane.min()) >= 0.0, name
    assert float(plane.max()) > 0.0, name
