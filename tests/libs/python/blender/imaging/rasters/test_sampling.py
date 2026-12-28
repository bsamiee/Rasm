"""Scrambled Sobol integration, disc mass conservation, occlusion, diffraction pupils, specks and noise."""

import math

from expression import NOTHING, Ok
import numpy
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm.rasters.camera.apertures import Aperture, Pupil
from rasm.rasters.frames import Raster, Rectangle
from rasm.rasters.sampling import noise
from rasm.rasters.sampling.integration import footprint, integrated, Population, Precision, Splats, transmitted
from rasm.rasters.sampling.noise import blue_noise_tile, ranks, rng, SEED_BOUND, Specks, stream, uniforms
from rasm.records.hashes import content_hash
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_precision_estimate_integrated_and_footprint_match_analytic_integrals() -> None:
    """Sobol integration is exact on constants and accurate on linear fields; footprint matches bilinear cell means."""
    precision = Precision(power=7, seed=11)
    p0 = precision.points(2, 0)
    assert p0.shape == (128, 2)
    assert numpy.all((p0 >= 0.0) & (p0 < 1.0))
    numpy.testing.assert_array_equal(p0, precision.points(2, 0))
    assert not numpy.array_equal(p0, precision.points(2, 1))

    est_const = settled(integrated(precision, lambda pts: Ok(numpy.full((len(pts), 1), 3.5)), ((1.0, -2.0), (4.0, 3.0)), precision=precision))
    assert est_const.replicates is None
    assert float(est_const.value[0]) == pytest.approx(52.5, abs=1e-12)
    assert float(est_const.standard_error[0]) == pytest.approx(0.0, abs=1e-12)
    est_linear = settled(integrated(precision, lambda pts: Ok((2.0 * pts[:, 0] + 3.0 * pts[:, 1])[:, None]), ((0.0, 0.0), (2.0, 3.0)), precision=precision))
    assert float(est_linear.value[0]) == pytest.approx(39.0, rel=1e-2)

    raster = Raster(bounds=Rectangle(right=4.0, top=2.0), shape=(2, 4))
    estimate = settled(footprint(lambda pts: Ok(numpy.column_stack((numpy.full(len(pts), -5.0), 1.5 * pts[:, 0] - 0.5 * pts[:, 1] + 4.0))), raster, precision))
    numpy.testing.assert_allclose(estimate.value[..., 0], -5.0, atol=1e-12)
    centers = raster.centers
    numpy.testing.assert_allclose(estimate.value[..., 1], 1.5 * centers[..., 0] - 0.5 * centers[..., 1] + 4.0, atol=1e-2)


def test_population_coverage_matches_a_disc_split_by_an_offset_pixel_boundary() -> None:
    """Compare estimated coverage with the analytic area of a circular segment."""
    population = Population(spacing=0.5, density=1.0, size=0.1, variation=0.0, spread=0.0, softness=0.0)
    discs = population.discs(Rectangle(left=-1.0, bottom=-1.0, right=2.0, top=2.0), stream=3)
    disc = next(item for item in discs if item.cell in {(0, 0), (0, 1), (1, 0), (1, 1)} and all(item is other or math.dist(item.center, other.center) > 4 * item.radius for other in discs))
    x, y = disc.center
    radius = disc.radius
    image = Raster(bounds=Rectangle(left=x - 1.5 * radius, right=x + 2.5 * radius, bottom=y - radius, top=y + radius), shape=(2, 2))
    estimate = settled(population.integrated(image, precision=Precision(power=11, seed=5), stream=3, paint=lambda tone: 0.2 + tone))
    cap = math.pi / 3 - math.sqrt(3) / 4
    expected = numpy.array([[(math.pi - cap) / 4, cap / 4]] * 2)
    numpy.testing.assert_allclose(estimate.value[..., 0], expected, atol=4e-3, rtol=0)
    assert estimate.value[..., 0].sum() == pytest.approx(math.pi / 2, abs=1e-12)
    numpy.testing.assert_allclose(estimate.value[..., 1], expected * (0.2 + disc.tone), atol=5e-3, rtol=0)


def test_transmittance_multiplies_opacity_from_overlapping_specks() -> None:
    """Overlapping particles must attenuate the same ray independently."""
    numpy.testing.assert_allclose(transmitted(numpy.empty(0), numpy.empty((0, 3))), [1.0, 1.0, 1.0])
    numpy.testing.assert_allclose(transmitted(numpy.array([0.5, 0.5]), numpy.array([[1.0, 0.0], [1.0, 1.0]])), [0.25, 0.5])
    numpy.testing.assert_allclose(transmitted(numpy.array([1.0]), numpy.array([[1.0]])), [0.0])


def test_pupil_kernel_has_unit_rgb_sums_centrosymmetry_and_respects_closed_or_zero_core(ocio_config: PyOpenColorIO.Config) -> None:
    """Diffraction kernel sums to 1 per RGB channel, is centrosymmetric for even blades, and yields NOTHING when closed."""
    data, camera = (Raster(bounds=Rectangle(), shape=shape) for shape in ((4, 5), (8, 8)))

    assert settled(Pupil(core=0.0).kernel(ocio_config, data, camera=camera)) is NOTHING
    assert settled(Pupil(iris=Aperture(obstruction=1.0)).kernel(ocio_config, data, camera=camera)) is NOTHING

    (kernel,) = settled(Pupil(iris=Aperture(blades=6, roundness=0.0), core=0.05).kernel(ocio_config, data, camera=camera)).to_list()
    assert kernel.shape == (7, 9, 3)
    assert float(kernel.min()) >= -1e-7
    numpy.testing.assert_allclose(kernel.sum(axis=(0, 1)), [1.0, 1.0, 1.0], atol=2e-4)
    numpy.testing.assert_allclose(kernel, kernel[::-1, ::-1], atol=1e-5)


def test_a_seed_gives_one_dirt_pattern_at_every_picture_size() -> None:
    """A picture four times as large, averaged down, shows the dirt of the small one at the same strength."""
    small, large = (Specks(seed=7).field((90 * scale, 160 * scale)) for scale in (1, 4))
    averaged = large.reshape(90, 4, 160, 4).mean(axis=(1, 3))
    assert numpy.corrcoef(small.ravel(), averaged.ravel())[0, 1] > 0.8
    assert float(small.mean()) == pytest.approx(float(large.mean()), rel=0.15)


def test_specks_gaussian_tile_normal_scores_correlated_ranks_and_streams() -> None:
    """Specks hits coverage quantile and 1x1 edge; tiles standardize and correlate; streams are deterministic within float32 mantissa."""
    field = Specks(coverage=0.25, scale=0.08, seed=7).field((64, 64))
    assert field.shape == (64, 64)
    assert numpy.all((field >= 0.0) & (field <= 1.0))
    assert float((field > 0.0).mean()) == pytest.approx(0.25, abs=0.02)

    assert numpy.isfinite(Specks(coverage=0.5, seed=3).field((1, 1))).all()

    tile_sharp, tile_smooth = (noise.gaussian_tile(rng(content_hash(Specks), 42), 32, 2, deviation=d) for d in (0.5, 3.0))
    assert tile_sharp.shape == (32, 32, 2)
    numpy.testing.assert_allclose(tile_sharp.mean(axis=(0, 1)), 0.0, atol=1e-5)
    numpy.testing.assert_allclose(numpy.sqrt((tile_sharp**2).mean(axis=(0, 1))), 1.0, atol=1e-5)
    assert float(noise.correlated(tile_smooth).mean()) > float(noise.correlated(tile_sharp).mean())

    checker = numpy.fromfunction(lambda r, c, _: numpy.where((r + c) % 2 == 0, 1.0, -1.0), (8, 8, 1), dtype=numpy.int32).astype(numpy.float32)
    numpy.testing.assert_allclose(noise.correlated(checker)[:, 0], [-1.0, -1.0, 1.0, 1.0], atol=1e-12)

    skewed = numpy.array([[[1.0], [1.0], [10.0], [100.0]]], dtype=numpy.float32)
    scored = noise.normal_scores(skewed)
    assert scored[0, 0, 0] == scored[0, 1, 0]
    assert scored[0, 1, 0] < scored[0, 2, 0] < scored[0, 3, 0]
    assert float(scored.mean()) == pytest.approx(0.0, abs=1e-5)
    assert float(numpy.sqrt((scored**2).mean())) == pytest.approx(1.0, abs=1e-5)

    rank_img = OpenImageIO.ImageBuf(numpy.array([[[0], [1]], [[2], [3]]], dtype=numpy.uint16))
    r_out = settled(ranks(rank_img))
    numpy.testing.assert_allclose(r_out[..., 0], [[2.5 / 4.0, 3.5 / 4.0], [0.5 / 4.0, 1.5 / 4.0]], atol=1e-6)

    s1 = stream(Pupil, Pupil.core, 1)
    s2 = stream(Pupil, Pupil.squeeze, 1)
    assert 0 <= s1 < SEED_BOUND
    assert s1 == stream(Pupil, Pupil.core, 1)
    assert s1 != s2

    keys = numpy.array([[0, 0], [0, 1], [1, 0]], dtype=numpy.int64)
    u1 = uniforms(keys, s1, 4, seed=9)
    assert u1.shape == (3, 4)
    assert numpy.all((u1 >= 0.0) & (u1 < 1.0))
    numpy.testing.assert_array_equal(u1, uniforms(keys, s1, 4, seed=9))
    numpy.testing.assert_array_equal(u1[::-1], uniforms(keys[::-1], s1, 4, seed=9))
    assert not numpy.array_equal(u1[0], u1[1])

    bn = blue_noise_tile(3)
    assert bn.shape == (256, 256, 3)
    assert bn.dtype == numpy.float32
    assert not bn.flags.writeable


@pytest.mark.parametrize("travel", [0.0, 0.3])
def test_a_nearer_shape_hides_what_lies_behind_it_for_as_long_as_the_shutter_is_open(travel: float) -> None:
    """Hard discs keep their area while they move together, and a disc behind a larger one of the same center shows nothing."""
    centers, radii = numpy.array([[0.3, 0.5], [0.3, 0.5], [0.6, 0.2]]), numpy.array([0.1, 0.05, 0.05])
    splats = Splats(
        keys=numpy.arange(3)[:, None],
        centers=centers,
        extents=radii + travel,
        radii=radii,
        gains=numpy.ones(3),
        cover=numpy.array([[1.0, 0.0, 0.0, 1.0], [0.0, 1.0, 0.0, 1.0], [0.0, 0.0, 1.0, 1.0]]),
        light=numpy.zeros((3, 3)),
    )
    raster = Raster(bounds=Rectangle(), shape=(40, 50))
    planes = settled(
        splats.sampled(
            raster,
            lambda shapes, times: Ok(centers[shapes] + numpy.stack((travel * times, numpy.zeros_like(times)), axis=-1)),
            lambda offsets: numpy.repeat((numpy.linalg.vector_norm(offsets, axis=-1) <= 1.0)[:, None], 3, axis=1).astype(numpy.float64),
            precision=Precision(power=8),
            shutter=(0.0, 1.0),
        )
    )
    areas = planes.mean(axis=0).sum(axis=(0, 1)) * numpy.prod(raster.step)
    numpy.testing.assert_allclose(areas, math.pi * numpy.array([0.01, 0.0, 0.0025, 0.0125]), atol=1e-9)
