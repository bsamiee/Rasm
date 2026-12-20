"""Exposure metering, samples, PQ peak, histograms, waveforms, clipping, false-color bands, and chromaticity."""

import math

import colour
from expression import NOTHING, Some
import numpy
import PyOpenColorIO
import pytest

from rasm.rasters.analysis.metering import ClippedCounts, Meter, Reach, Samples, TileTones
from rasm.rasters.analysis.scopes import Bands, Chromaticity, ChromaticProfile, Clipping, Histogram, StopHistogram, Vectorscope
from rasm.rasters.color import colorimetry
from rasm.rasters.color.processors import GRAY, WorkingSpace
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.geometry.frames import Region
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SAMPLES_AND_METER]


def test_samples_unassociates_color_tracks_coverage_and_computes_stops_peak_and_stats(ocio_config: PyOpenColorIO.Config) -> None:
    """Samples strips premultiplication, drops alpha=0 and non-finite luminance, and computes exact stops and ST 2084 peak."""
    plane = numpy.array([[[0.09, 0.09, 0.09, 0.5], [0.36, 0.36, 0.36, 1.0]], [[0.9, 0.9, 0.9, 0.0], [numpy.nan, 0.18, 0.18, 1.0]]], dtype=numpy.float32)
    samples = settled(Samples.of(ocio_config, plane))
    numpy.testing.assert_allclose(samples.color[0, 0], [0.18, 0.18, 0.18], atol=1e-6)
    assert samples.covered.tolist() == [[True, True], [False, True]]
    assert samples.finite.tolist() == [[True, True], [False, False]]

    assert tuple(Samples.stops(numpy.array([value])) for value in (GRAY, GRAY * 4, -1.0)) == pytest.approx((0.0, -2.0, math.log2(GRAY / Samples.floor)), abs=1e-12)

    (extent,) = samples.extent().to_list()
    assert (extent.low, extent.white) == pytest.approx((0.18, 0.36), rel=1e-4)
    numpy.testing.assert_allclose(samples.mean().to_list(), [[0.27, 0.27, 0.27]], atol=1e-5)
    assert samples.log_statistics().to_list()[0] == pytest.approx((math.log2(math.sqrt(0.18 * 0.36)), math.log2(0.36), math.log2(0.18)), rel=1e-4)

    pq_100 = float(colour.models.eotf_inverse_ST2084(100.0))
    pq_plane = numpy.full((2, 2, 3), pq_100, dtype=numpy.float32)
    (peak,) = settled(Samples.of(ocio_config, pq_plane)).peak().to_list()
    assert peak == pytest.approx(100.0, rel=1e-4)

    wf = samples.waveform((2, 4))
    assert wf.shape == (4, 4, 2)
    assert float(wf[0].sum()) == 2.0

    empty_alpha = numpy.full((2, 2, 4), (0.5, 0.5, 0.5, 0.0), dtype=numpy.float32)
    empty_samples = settled(Samples.of(ocio_config, empty_alpha))
    assert (empty_samples.peak(), empty_samples.percentile(50.0), empty_samples.mean(), empty_samples.extent(), empty_samples.log_statistics()) == (NOTHING,) * 5


def test_meter_trims_percentiles_weights_center_and_returns_nothing_on_zero_weights(ocio_config: PyOpenColorIO.Config) -> None:
    """Meter trims extreme outliers, obeys center_weight, and returns NOTHING when weighted mass vanishes."""
    vals = numpy.array([0.001, GRAY, GRAY, GRAY, GRAY, 100.0], dtype=numpy.float32)
    strip = numpy.repeat(vals[None, :, None], 3, axis=-1)
    (trimmed,) = settled(Meter(low=20.0, high=80.0).stops(ocio_config, strip)).to_list()
    assert trimmed == pytest.approx(0.0, abs=1e-4)

    border_only = numpy.zeros((8, 8, 4), dtype=numpy.float32)
    border_only[0, 0] = (GRAY, GRAY, GRAY, 1.0)
    assert settled(Meter(center_weight=1.0).stops(ocio_config, border_only)) is NOTHING
    (unweighted,) = settled(Meter().stops(ocio_config, border_only)).to_list()
    assert unweighted == pytest.approx(0.0, abs=1e-4)

    split = numpy.full((4, 4, 3), GRAY * 2.0, dtype=numpy.float32)
    split[:, :2] = GRAY / 2.0
    readings = [settled(Meter(region=Region(left=left, right=right)).stops(ocio_config, split)).to_list() for left, right in ((0.0, 0.5), (0.5, 1.0))]
    assert readings == [[pytest.approx(1.0, abs=1e-4)], [pytest.approx(-1.0, abs=1e-4)]]


# --- [HISTOGRAM_AND_CLIPPING]


def test_histogram_edges_clipping_counts_and_nan_mask_exclusion(ocio_config: PyOpenColorIO.Config) -> None:
    """Histogram bins sum to covered pixels, count out-of-range channels, and exclude NaN from masks."""
    edges = Histogram.edges()
    assert edges.size == 255 + 256 * 4 + 1
    assert numpy.all(numpy.diff(edges) > 0.0)

    plane = numpy.array([[[-0.2, 0.5, 1.2, 1.0], [0.25, 0.25, 0.25, 1.0]], [[-5.0, 5.0, 5.0, 0.0], [0.0, 1.0, 2.0, 1.0]]], dtype=numpy.float32)
    hist = settled(Histogram.of(ocio_config, plane, clip=Some((0.0, 1.0))))
    assert int(hist.counts.sum()) == 3
    numpy.testing.assert_array_equal(hist.channels.sum(axis=1), [3, 3, 3])
    (clipped,) = hist.clipped.to_list()
    assert isinstance(clipped, ClippedCounts)
    numpy.testing.assert_array_equal(clipped.channels[0], [1, 0, 0])
    numpy.testing.assert_array_equal(clipped.channels[1], [0, 1, 2])
    assert (clipped.low_union_count, clipped.high_union_count, clipped.covered_count) == (1, 2, 3)
    assert clipped.high_percent == pytest.approx(200.0 / 3.0)

    probe = numpy.array([-1.0, 0.0, 0.5, 1.0, 16.0, numpy.nan, numpy.inf], dtype=numpy.float64)
    all_mask = Histogram.mask(probe, 0, edges.size)
    assert all_mask.tolist() == [True, True, True, True, True, False, True]


@pytest.mark.parametrize("dtype", [numpy.uint8, numpy.uint16])
def test_clipping_flags_endpoint_codes_on_covered_pixels_only(dtype: type[numpy.uint8 | numpy.uint16]) -> None:
    """Clipping marks exact 0 and dtype max on covered pixels while ignoring transparent pixels."""
    top = int(numpy.iinfo(dtype).max)
    mid = top // 2
    codes = numpy.array([[[0, mid, top, top], [mid, mid, mid, top]], [[0, 0, top, 0], [0, 0, 0, 1]]], dtype=dtype)
    clip = Clipping.of(codes)
    numpy.testing.assert_array_equal(clip.low_channels, [[[True, False, False], [False, False, False]], [[False, False, False], [True, True, True]]])
    numpy.testing.assert_array_equal(clip.high_channels, [[[False, False, True], [False, False, False]], [[False, False, False], [False, False, False]]])


# --- [BANDS_AND_CHROMATICITY]


def test_bands_detects_stepped_false_color_view_and_returns_nothing_for_continuous_view(ocio_config: PyOpenColorIO.Config) -> None:
    """Stepped false-color views return their discrete colors and stop edges; smooth views return NOTHING."""
    smooth = DisplayView(display="sRGB - Display", view="Un-tone-mapped")
    assert settled(Bands.of(ocio_config, smooth, (-4.0, 4.0))) is NOTHING

    step_cfg = PyOpenColorIO.Config()
    step_cfg.setVersion(2, 0)
    scene = PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_SCENE, name="lin_rec709_scene")
    display = PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_DISPLAY, name="sRGB - Display")
    step_cfg.addColorSpace(scene)
    step_cfg.addColorSpace(display)
    step_cfg.setRole(PyOpenColorIO.ROLE_SCENE_LINEAR, "lin_rec709_scene")

    palette = numpy.array([[0.0, 0.0, 0.2], [0.2, 0.5, 0.2], [0.7, 0.7, 0.1], [1.0, 0.1, 0.1]], dtype=numpy.float32)
    lut = PyOpenColorIO.Lut1DTransform(length=256)
    lut.setData(numpy.repeat(palette, 64, axis=0).reshape(-1))
    shaper = PyOpenColorIO.AllocationTransform(allocation=PyOpenColorIO.ALLOCATION_LG2, vars=[-4.0, 4.0])
    vt = PyOpenColorIO.ViewTransform(PyOpenColorIO.REFERENCE_SPACE_SCENE, name="FalseColor", fromReference=PyOpenColorIO.GroupTransform([shaper, lut]))
    step_cfg.addViewTransform(vt)
    step_cfg.addDisplayView(display="sRGB - Display", view="FalseColor", viewTransform="FalseColor", displayColorSpaceName="sRGB - Display")

    (bands,) = settled(Bands.of(step_cfg, DisplayView(display="sRGB - Display", view="FalseColor"), (-4.0, 4.0))).to_list()
    assert bands.colors.shape == (4, 3)
    assert bands.edges.shape == (3,)
    assert numpy.all(numpy.diff(bands.edges) > 0.0)


def test_chromaticity_bins_d65_gray_and_reports_working_and_optional_display_primaries(ocio_config: PyOpenColorIO.Config) -> None:
    """Neutral Rec.709 pixels accumulate at D65 xy; Raw data view omits display chromaticities."""
    plane = numpy.full((3, 4, 4), (0.5, 0.5, 0.5, 1.0), dtype=numpy.float32)
    plane[0, 0, 3] = 0.0
    extent = colorimetry.diagram_extent()

    shown = settled(Chromaticity.of(ocio_config, plane, DisplayView(display="sRGB - Display", view="Un-tone-mapped"), (80, 90), extent))
    assert float(shown.trace.sum()) == 11.0
    assert shown.display.is_some()
    numpy.testing.assert_allclose(shown.working[3], [0.3127, 0.3290], atol=2e-4)
    peak_x, peak_y = numpy.unravel_index(int(numpy.argmax(shown.trace)), shown.trace.shape)
    assert abs((peak_x + 0.5) / 80 * float(extent[0]) - 0.3127) < 0.02
    assert abs((peak_y + 0.5) / 90 * float(extent[1]) - 0.3290) < 0.02

    raw_chrom = settled(Chromaticity.of(ocio_config, plane, DisplayView(display="sRGB - Display", view="Raw"), (80, 90), extent))
    assert raw_chrom.display is NOTHING


def test_stop_histogram_vectorscope_reach_tiles_and_wide_gamut_working_space(ocio_config: PyOpenColorIO.Config) -> None:
    """StopHistogram maps 0.18 to 0 stops with union clipping; Vectorscope, Reach, TileTones, ChromaticProfile, and wide-gamut WorkingSpace agree."""
    quad = numpy.array([[[2.0, 2.0, 2.0, 1.0], [2.0, 0.5, 0.5, 1.0]], [[0.18, 0.18, 0.18, 1.0], [5.0, 5.0, 5.0, 0.0]]], dtype=numpy.float32)
    graded_quad = quad * numpy.array([0.5, 0.5, 0.5, 1.0], dtype=numpy.float32)
    stop_hist = settled(StopHistogram.of(ocio_config, quad, graded=graded_quad, clip=(0.0, 1.0)))
    assert stop_hist.edges[0] == pytest.approx(-8.0)
    assert stop_hist.edges[-1] == pytest.approx(6.0)
    assert int(stop_hist.ungraded.sum()) == 3
    assert stop_hist.graded.is_some()
    assert stop_hist.clipped.high_union_count == 2
    assert stop_hist.clipped.covered_count == 3
    assert stop_hist.clipped.high_percent == pytest.approx(200.0 / 3.0, rel=1e-4)
    zero_bin = int(numpy.searchsorted(stop_hist.edges, 0.0, side="right")) - 1
    assert stop_hist.ungraded[zero_bin] == 1

    neutral = numpy.full((8, 8, 4), (0.5, 0.5, 0.5, 1.0), dtype=numpy.float32)
    scope = settled(Vectorscope.of(ocio_config, neutral, (16, 16)))
    assert float(scope.trace.sum()) == 64.0
    assert scope.inverse.shape == (3, 3)

    after = neutral.copy()
    after[2, 5, :3] = (0.9, 0.5, 0.5)
    reach = settled(Reach.of(neutral, after, quantile=0.96))
    assert reach.peak == pytest.approx(0.4, abs=1e-6)
    assert reach.hotspot == pytest.approx(((5 + 0.5) / 8, 1.0 - (2 + 0.5) / 8), abs=1e-6)
    assert reach.gain > 0.0

    tones = settled(TileTones.of(ocio_config, neutral, (2, 2)))
    assert tones.means.shape == (2, 2)
    assert tones.coverage.shape == (2, 2)
    profile = settled(ChromaticProfile.of(ocio_config, neutral))
    assert profile.mean_chroma == pytest.approx(0.0, abs=1e-6)
    assert profile.peak_chroma == pytest.approx(0.0, abs=1e-6)

    aces = WorkingSpace(name="ACEScg", interop_id="lin_ap1_scene")
    rec2020 = WorkingSpace(name="Linear Rec.2020", interop_id="lin_rec2020_scene")
    pure_red = numpy.full((2, 2, 3), (1.0, 0.0, 0.0), dtype=numpy.float32)
    aces_luma = float(settled(Samples.of(ocio_config, pure_red, working=aces)).luminance[0, 0])
    rec2020_luma = float(settled(Samples.of(ocio_config, pure_red, working=rec2020)).luminance[0, 0])
    assert aces_luma == pytest.approx(0.26767218, abs=5e-4)
    assert rec2020_luma == pytest.approx(0.26270021, abs=5e-4)
