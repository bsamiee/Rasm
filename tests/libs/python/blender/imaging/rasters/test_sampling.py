"""Integrals over pixels, shapes drawn into them, diffraction, and patterns that stay with their seed."""

import math

from expression import NOTHING, Ok
import numpy
import PyOpenColorIO
import pytest

from rasm.rasters.camera.lenses import Aperture, Pupil
from rasm.rasters.frames import Raster, Rectangle
from rasm.rasters.sampling.integration import Estimate, footprints, Population, Precision, Splats
from rasm.rasters.sampling.noise import Specks, uniforms
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [INTEGRALS]


def test_the_mean_of_a_plane_over_a_pixel_is_its_value_at_the_center() -> None:
    """Samples fill the whole square of each pixel evenly."""
    raster = Raster(bounds=Rectangle(right=4.0, top=2.0), shape=(2, 4))
    precision = Precision(power=7, seed=11)
    means = settled(Estimate.gathered(footprints(lambda points: Ok((points @ [1.5, -0.5])[:, None]), raster, precision), precision))
    numpy.testing.assert_allclose(means.value[..., 0], raster.centers @ [1.5, -0.5], atol=1e-2)


# --- [SHAPES]


def test_population_coverage_matches_a_disc_split_by_an_offset_pixel_boundary() -> None:
    """Compare estimated coverage with the analytic area of a circular segment."""
    population = Population(spacing=0.5, density=1.0, size=0.1, variation=0.0, spread=0.0, softness=0.0)
    discs = population.discs(Rectangle(left=-1.0, bottom=-1.0, right=2.0, top=2.0), stream=3)
    disc = next(item for item in discs if item.cell in {(0, 0), (0, 1), (1, 0), (1, 1)} and all(item is other or math.dist(item.center, other.center) > 4 * item.radius for other in discs))
    (x, y), radius = disc.center, disc.radius
    image = Raster(bounds=Rectangle(left=x - 1.5 * radius, right=x + 2.5 * radius, bottom=y - radius, top=y + radius), shape=(2, 2))
    precision = Precision(power=11, seed=5)
    estimate = settled(Estimate.gathered(population.sampled(image, precision=precision, stream=3, paint=lambda tone: 0.2 + tone), precision))
    cap = math.pi / 3 - math.sqrt(3) / 4
    expected = numpy.array([[(math.pi - cap) / 4, cap / 4]] * 2)
    numpy.testing.assert_allclose(estimate.value[..., 0], expected, atol=4e-3, rtol=0)
    assert estimate.value[..., 0].sum() == pytest.approx(math.pi / 2, abs=1e-12)
    numpy.testing.assert_allclose(estimate.value[..., 1], expected * (0.2 + disc.tone), atol=5e-3, rtol=0)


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


def test_diffraction_spreads_light_alike_to_opposite_sides_and_keeps_all_of_it(ocio_config: PyOpenColorIO.Config) -> None:
    """The far field of a real pupil has the same power at opposite angles, and a closed iris or a core of no size spreads none."""
    data, camera = (Raster(bounds=Rectangle(), shape=shape) for shape in ((4, 5), (8, 8)))
    (kernel,) = settled(Pupil(iris=Aperture(blades=5, roundness=0.0), core=0.05).kernel(ocio_config, data, camera=camera)).to_list()
    assert kernel.shape == (7, 9, 3)
    numpy.testing.assert_allclose(kernel.sum(axis=(0, 1)), 1.0, atol=2e-4)
    numpy.testing.assert_allclose(kernel, kernel[::-1, ::-1], atol=1e-5)
    for pupil in (Pupil(core=0.0), Pupil(iris=Aperture(obstruction=1.0))):
        assert settled(pupil.kernel(ocio_config, data, camera=camera)) is NOTHING


# --- [PATTERNS]


def test_a_seed_gives_one_dirt_pattern_at_every_picture_size() -> None:
    """A picture four times as large, averaged down, shows the dirt of the small one at the same strength."""
    small, large = (Specks(seed=7).field((90 * scale, 160 * scale)) for scale in (1, 4))
    averaged = large.reshape(90, 4, 160, 4).mean(axis=(1, 3))
    assert numpy.corrcoef(small.ravel(), averaged.ravel())[0, 1] > 0.8
    assert float(small.mean()) == pytest.approx(float(large.mean()), rel=0.15)


def test_a_cell_draws_the_same_numbers_in_whatever_tile_it_falls() -> None:
    """Grain and rain drawn tile by tile or frame by frame would otherwise jump at each border."""
    cells = numpy.array([[0, 0], [0, 1], [1, 0]], dtype=numpy.int64)
    draws = uniforms(cells, 5, 4, seed=9)
    assert ((draws >= 0.0) & (draws < 1.0)).all()
    assert len(numpy.unique(draws)) == draws.size
    numpy.testing.assert_array_equal(uniforms(cells[[2, 0]], 5, 4, seed=9), draws[[2, 0]])
