"""Scrambled Sobol integration, disc mass conservation, occlusion, diffraction pupils, specks, and noise tiles."""

import math

from expression import NOTHING, Ok
import numpy as np
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm_imaging import Aperture, Estimate, footprint, integrated, Population, Precision, Pupil, ranks, Raster, Region, rng, SEED_BOUND, Specks, stream, tiles, transmitted, uniforms
from rasm_records import content_hash
from rasm_testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [INTEGRATION_AND_POPULATION]


def test_precision_estimate_integrated_and_footprint_match_analytic_integrals() -> None:
    """Sobol integration is exact on constants and accurate on linear fields; footprint matches bilinear cell means."""
    precision = Precision(power=7, replicates=4, seed=11)
    p0 = precision.points(2, 0)
    assert p0.shape == (128, 2)
    assert float(p0.min()) >= 0.0
    assert float(p0.max()) < 1.0
    np.testing.assert_array_equal(p0, precision.points(2, 0))
    assert not np.array_equal(p0, precision.points(2, 1))

    est_const = settled(integrated(precision, lambda pts: Ok(np.full((len(pts), 1), 3.5)), ((1.0, -2.0), (4.0, 3.0)), precision=precision))
    assert float(est_const.value[0]) == pytest.approx(52.5, abs=1e-12)
    assert float(est_const.standard_error[0]) == pytest.approx(0.0, abs=1e-12)
    held = est_const.holding("tag")
    assert held.value == "tag"
    np.testing.assert_array_equal(held.replicates, est_const.replicates)

    est_linear = settled(integrated(precision, lambda pts: Ok((2.0 * pts[:, 0] + 3.0 * pts[:, 1])[:, None]), ((0.0, 0.0), (2.0, 3.0)), precision=precision))
    assert float(est_linear.value[0]) == pytest.approx(39.0, rel=1e-2)

    raster = Raster(bounds=Region(left=0.0, bottom=0.0, right=4.0, top=2.0), shape=(2, 4))
    fp_const = settled(footprint(lambda pts: Ok(np.full((len(pts), 2), (2.0, -5.0))), raster, precision))
    np.testing.assert_allclose(fp_const.value[..., 0], 2.0, atol=1e-12)
    np.testing.assert_allclose(fp_const.value[..., 1], -5.0, atol=1e-12)

    fp_lin = settled(footprint(lambda pts: Ok((1.5 * pts[:, 0] - 0.5 * pts[:, 1] + 4.0)[:, None]), raster, precision))
    centers = raster.centers
    expected = 1.5 * centers[..., 0] - 0.5 * centers[..., 1] + 4.0
    np.testing.assert_allclose(fp_lin.value[..., 0], expected, atol=1e-2)


def test_population_integrated_conserves_disc_mass_and_transmitted_multiplies_occlusion() -> None:
    """Splatting hard discs strictly inside a raster conserves total analytic disc area; transmitted multiplies (1 - g*c)."""
    pop = Population(spacing=0.5, density=1.0, size=0.2, variation=0.0, spread=0.0, softness=0.0)
    inner = Region(left=0.0, bottom=0.0, right=1.0, top=1.0)
    discs = pop.discs(inner, stream=3)
    in_inner = [d for d in discs if 0.0 <= d.cell[0] < 2 and 0.0 <= d.cell[1] < 2]
    assert len(in_inner) == 4

    padded = Raster(bounds=Region(left=-1.0, bottom=-1.0, right=2.0, top=2.0), shape=(12, 12))
    all_discs = pop.discs(padded.bounds, stream=3)
    strictly_inside = [d for d in all_discs if -1.0 + d.radius < d.center[0] < 2.0 - d.radius and -1.0 + d.radius < d.center[1] < 2.0 - d.radius]
    est = settled(pop.integrated(padded, precision=Precision(power=8, replicates=3, seed=5), stream=3, paint=lambda _: 2.0))
    pixel_area = float(np.prod(padded.step))
    total_mass = float(est.value[..., 0].sum()) * pixel_area
    expected_min = sum(math.pi * d.radius**2 * d.gain for d in strictly_inside)
    expected_max = sum(math.pi * d.radius**2 * d.gain for d in all_discs)
    assert expected_min - 1e-4 <= total_mass <= expected_max + 1e-4
    np.testing.assert_allclose(est.value[..., 1], est.value[..., 0] * 2.0, atol=1e-12)

    np.testing.assert_allclose(transmitted(np.empty(0), np.empty((0, 3))), [1.0, 1.0, 1.0])
    np.testing.assert_allclose(transmitted(np.array([0.5, 0.5]), np.array([[1.0, 0.0], [1.0, 1.0]])), [0.25, 0.5])
    np.testing.assert_allclose(transmitted(np.array([1.0]), np.array([[1.0]])), [0.0])


# --- [PUPIL_SPECKS_AND_TILES]


def test_pupil_kernel_has_unit_rgb_sums_centrosymmetry_and_respects_closed_or_zero_core() -> None:
    """Diffraction kernel sums to 1 per RGB channel, is centrosymmetric for even blades, and yields NOTHING when closed."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    data = Raster(bounds=Region(left=0.0, bottom=0.0, right=1.0, top=1.0), shape=(4, 5))
    camera = Raster(bounds=Region(left=0.0, bottom=0.0, right=1.0, top=1.0), shape=(8, 8))

    assert settled(Pupil(core=0.0).kernel(config, data, camera=camera)) is NOTHING
    assert settled(Pupil(iris=Aperture(obstruction=1.0)).kernel(config, data, camera=camera)) is NOTHING

    (kernel,) = settled(Pupil(iris=Aperture(blades=6, roundness=0.0), core=0.05).kernel(config, data, camera=camera)).to_list()
    assert kernel.shape == (7, 9, 3)
    assert float(kernel.min()) >= -1e-7
    np.testing.assert_allclose(kernel.sum(axis=(0, 1)), [1.0, 1.0, 1.0], atol=2e-4)
    np.testing.assert_allclose(kernel, kernel[::-1, ::-1], atol=1e-5)


def test_specks_gaussian_tile_normal_scores_correlated_ranks_and_streams() -> None:
    """Specks hits coverage quantile and 1x1 edge; tiles standardize and correlate; streams are deterministic within float32 mantissa."""
    field = Specks(coverage=0.25, scale=0.08, seed=7).field((64, 64))
    assert field.shape == (64, 64)
    assert float(field.min()) == 0.0
    assert float(field.max()) <= 1.0
    assert float((field > 0.0).mean()) == pytest.approx(0.25, abs=0.02)

    tiny = Specks(coverage=0.5, seed=3).field((1, 1))
    assert tiny.shape == (1, 1)
    assert np.all(np.isfinite(tiny))

    gen = rng(content_hash(Estimate), 42)
    tile_sharp = tiles.gaussian_tile(gen, 32, 2, deviation=0.5)
    tile_smooth = tiles.gaussian_tile(rng(content_hash(Estimate), 42), 32, 2, deviation=3.0)
    assert tile_sharp.shape == (32, 32, 2)
    np.testing.assert_allclose(tile_sharp.mean(axis=(0, 1)), 0.0, atol=1e-5)
    np.testing.assert_allclose(np.sqrt((tile_sharp**2).mean(axis=(0, 1))), 1.0, atol=1e-5)
    assert float(tiles.correlated(tile_smooth).mean()) > float(tiles.correlated(tile_sharp).mean())

    checker = np.fromfunction(lambda r, c, _: np.where((r + c) % 2 == 0, 1.0, -1.0), (8, 8, 1), dtype=np.int32).astype(np.float32)
    np.testing.assert_allclose(tiles.correlated(checker)[:, 0], [-1.0, -1.0, 1.0, 1.0], atol=1e-12)

    skewed = np.array([[[1.0], [1.0], [10.0], [100.0]]], dtype=np.float32)
    scored = tiles.normal_scores(skewed)
    assert scored[0, 0, 0] == scored[0, 1, 0]
    assert scored[0, 1, 0] < scored[0, 2, 0] < scored[0, 3, 0]
    assert float(scored.mean()) == pytest.approx(0.0, abs=1e-5)
    assert float(np.sqrt((scored**2).mean())) == pytest.approx(1.0, abs=1e-5)

    rank_img = OpenImageIO.ImageBuf(np.array([[[0], [1]], [[2], [3]]], dtype=np.uint16))
    r_out = settled(ranks(rank_img))
    np.testing.assert_allclose(r_out[..., 0], [[2.5 / 4.0, 3.5 / 4.0], [0.5 / 4.0, 1.5 / 4.0]], atol=1e-6)

    s1 = stream(Pupil, Pupil.core, 1)
    s2 = stream(Pupil, Pupil.squeeze, 1)
    assert 0 <= s1 < SEED_BOUND
    assert s1 == stream(Pupil, Pupil.core, 1)
    assert s1 != s2

    keys = np.array([[0, 0], [0, 1], [1, 0]], dtype=np.int64)
    u1 = uniforms(keys, s1, 4, seed=9)
    assert u1.shape == (3, 4)
    assert float(u1.min()) >= 0.0
    assert float(u1.max()) < 1.0
    np.testing.assert_array_equal(u1, uniforms(keys, s1, 4, seed=9))
    assert not np.array_equal(u1[0], u1[1])
