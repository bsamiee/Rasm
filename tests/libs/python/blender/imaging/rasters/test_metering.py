"""Exposure and peak of a picture, and the scopes that show its colors."""

from expression import NOTHING
import numpy
import PyOpenColorIO
import pytest

from rasm.rasters.analysis.metering import Meter, Samples
from rasm.rasters.analysis.scopes import Chromaticity, StopHistogram, Vectorscope
from rasm.rasters.color.colour_science import colour
from rasm.rasters.color.processors import REC709_SCENE
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.frames import Rectangle
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [METERING]


def test_samples_read_straight_color_and_leave_out_what_nothing_covers(ocio_config: PyOpenColorIO.Config) -> None:
    """Half-covered light counts at its full strength, while transparent and broken pixels count for nothing."""
    plane = numpy.array([[[0.09, 0.09, 0.09, 0.5], [0.36, 0.36, 0.36, 1.0]], [[0.9, 0.9, 0.9, 0.0], [numpy.nan, 0.18, 0.18, 1.0]]], dtype=numpy.float32)
    samples = settled(Samples.of(ocio_config, plane))
    (mean,), (extent,) = samples.mean().to_list(), samples.extent().to_list()
    numpy.testing.assert_allclose((*mean, extent.low, extent.white), (0.27, 0.27, 0.27, 0.18, 0.36), rtol=1e-4)
    clear = settled(Samples.of(ocio_config, numpy.zeros((2, 2, 4), dtype=numpy.float32)))
    assert (clear.mean(), clear.extent(), clear.peak()) == (NOTHING, NOTHING, NOTHING)


def test_a_pq_code_peaks_at_the_luminance_of_st_2084(ocio_config: PyOpenColorIO.Config) -> None:
    """SMPTE ST 2084 codes 100 cd/m² as 0.5081."""
    (peak,) = settled(Samples.of(ocio_config, numpy.full((2, 2, 3), 0.50807842, dtype=numpy.float32))).peak().to_list()
    assert peak == pytest.approx(100.0, rel=1e-4)


def test_a_meter_counts_stops_to_middle_gray_from_the_samples_it_keeps(ocio_config: PyOpenColorIO.Config) -> None:
    """Trims drop a shadow and a spark, a region reads its own half, and a weight of the middle alone finds nothing in a corner."""
    strip = numpy.repeat(numpy.array([[0.001, 0.18, 0.18, 0.18, 0.18, 100.0]], dtype=numpy.float32)[..., None], 3, axis=-1)
    split = numpy.full((4, 4, 3), 0.36, dtype=numpy.float32)
    split[:, :2] = 0.09
    corner = numpy.zeros((8, 8, 4), dtype=numpy.float32)
    corner[0, 0] = (0.18, 0.18, 0.18, 1.0)
    for meter, plane, stops in (
        (Meter(low=20.0, high=80.0), strip, [0.0]),
        (Meter(region=Rectangle(right=0.5)), split, [1.0]),
        (Meter(region=Rectangle(left=0.5)), split, [-1.0]),
        (Meter(), corner, [0.0]),
        (Meter(center_weight=1.0), corner, []),
    ):
        assert settled(meter.stops(ocio_config, plane)).to_list() == pytest.approx(stops, abs=1e-4)


# --- [SCOPES]


def test_a_primary_lies_at_its_published_chromaticity(ocio_config: PyOpenColorIO.Config) -> None:
    """Red of BT.709 gathers at x 0.64 and y 0.33 without its transparent pixel, and a view of raw data has no primaries to draw."""
    plane = numpy.full((3, 4, 4), (1.0, 0.0, 0.0, 1.0), dtype=numpy.float32)
    plane[0, 0, 3] = 0.0
    shown, raw = (
        settled(Chromaticity.of(ocio_config, plane, DisplayView(display="sRGB - Display", view=view), (80, 90), numpy.array([0.8, 0.9]), working=REC709_SCENE)) for view in ("Un-tone-mapped", "Raw")
    )
    ((x, y),) = numpy.argwhere(shown.trace)
    assert shown.trace[x, y] == 11.0
    assert ((x + 0.5) / 100, (y + 0.5) / 100) == pytest.approx((0.64, 0.33), abs=0.006)
    assert (shown.display.is_some(), raw.display) == (True, NOTHING)


def test_scopes_place_graded_exposure_and_signed_chroma_in_distinct_bins(ocio_config: PyOpenColorIO.Config) -> None:
    """Check stop and vectorscope bins against known sample values, outliers in the outer bins."""
    exposure = (0.18 * numpy.exp2([-8.0, -0.5, 0.5, 4.0])).astype(numpy.float32)
    rows = numpy.column_stack((numpy.repeat(exposure[:, None], 3, axis=1), numpy.ones(4, dtype=numpy.float32)))
    plane = numpy.array([[*rows, [50, 50, 50, 0]]], dtype=numpy.float32)
    graded = plane * numpy.array([2**-0.75] * 3 + [1], dtype=numpy.float32)
    histogram = settled(StopHistogram.of(ocio_config, plane, graded=graded, bins=4, stop_range=(-2.0, 2.0), working=REC709_SCENE))
    numpy.testing.assert_array_equal((histogram.ungraded, *histogram.graded.to_list()), [[1, 1, 1, 1], [2, 1, 0, 1]])
    assert (histogram.clipped.high_union_count, histogram.clipped.covered_count) == (1, 4)

    colors = numpy.array([[[0.68, 0.28, 0.18, 1.0], [0.16, 0.24, 0.72, 1.0], [0.99, 0.4, 0.6, 0.0]]], dtype=numpy.float32)
    codes = colour.RGB_to_YCbCr(colors[0, :2, :3], out_legal=False)
    scope = settled(Vectorscope.of(ocio_config, colors, (10, 12), working=REC709_SCENE))
    expected = numpy.zeros((12, 10))
    expected[numpy.floor((codes[:, 2] + 0.5) * 12).astype(int), numpy.floor((codes[:, 1] + 0.5) * 10).astype(int)] = 1
    numpy.testing.assert_array_equal(scope.trace, expected)
    numpy.testing.assert_allclose(codes @ scope.inverse.T, colors[0, :2, :3], atol=2e-4)
