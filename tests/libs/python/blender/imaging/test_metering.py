"""Exposure metering, samples, PQ peak, histograms, waveforms, clipping, false-color bands, and chromaticity."""

import math

import colour
from expression import NOTHING, Some
import numpy as np
import PyOpenColorIO
import pytest

from rasm_imaging import Bands, Chromaticity, Clipping, colorimetry, DisplayView, GRAY, Histogram, Meter, Region, Samples
from rasm_testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SAMPLES_AND_METER]


def test_samples_unassociates_color_tracks_coverage_and_computes_stops_peak_and_stats() -> None:
    """Samples strips premultiplication, drops alpha=0 and non-finite luminance, and computes exact stops and ST 2084 peak."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    plane = np.array(
        [
            [[0.09, 0.09, 0.09, 0.5], [0.36, 0.36, 0.36, 1.0]],
            [[0.9, 0.9, 0.9, 0.0], [np.nan, 0.18, 0.18, 1.0]],
        ],
        dtype=np.float32,
    )
    samples = settled(Samples.of(config, plane))
    np.testing.assert_allclose(samples.color[0, 0], [0.18, 0.18, 0.18], atol=1e-6)
    assert samples.covered.tolist() == [[True, True], [False, True]]
    assert samples.finite.tolist() == [[True, True], [False, False]]

    assert Samples.stops(np.array([GRAY])) == pytest.approx(0.0, abs=1e-12)
    assert Samples.stops(np.array([GRAY * 4.0])) == pytest.approx(-2.0, abs=1e-12)
    assert Samples.stops(np.array([-1.0])) == pytest.approx(math.log2(GRAY / Samples.floor), abs=1e-12)

    (extent,) = samples.extent().to_list()
    assert extent.low == pytest.approx(0.18, rel=1e-4)
    assert extent.white == pytest.approx(0.36, rel=1e-4)
    (mean_rgb,) = samples.mean().to_list()
    np.testing.assert_allclose(mean_rgb, [0.27, 0.27, 0.27], atol=1e-5)
    (log_mean, log_max, log_min) = samples.log_statistics().to_list()[0]
    assert log_min == pytest.approx(math.log2(0.18), rel=1e-4)
    assert log_max == pytest.approx(math.log2(0.36), rel=1e-4)
    assert log_mean == pytest.approx(0.5 * (log_min + log_max), rel=1e-4)

    pq_100 = float(colour.models.eotf_inverse_ST2084(100.0))
    pq_plane = np.full((2, 2, 3), pq_100, dtype=np.float32)
    (peak,) = settled(Samples.of(config, pq_plane)).peak().to_list()
    assert peak == pytest.approx(100.0, rel=1e-4)

    wf = samples.waveform((2, 4))
    assert wf.shape == (4, 4, 2)
    assert float(wf[0].sum()) == 2.0

    empty_alpha = np.full((2, 2, 4), (0.5, 0.5, 0.5, 0.0), dtype=np.float32)
    empty_samples = settled(Samples.of(config, empty_alpha))
    assert empty_samples.peak() is NOTHING
    assert empty_samples.percentile(50.0) is NOTHING
    assert empty_samples.mean() is NOTHING
    assert empty_samples.extent() is NOTHING
    assert empty_samples.log_statistics() is NOTHING


def test_meter_trims_percentiles_weights_center_and_returns_nothing_on_zero_weights() -> None:
    """Meter trims extreme outliers, obeys center_weight, and returns NOTHING when weighted mass vanishes."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    vals = np.array([0.001, GRAY, GRAY, GRAY, GRAY, 100.0], dtype=np.float32)
    strip = np.repeat(vals[None, :, None], 3, axis=-1)
    (trimmed,) = settled(Meter(low=20.0, high=80.0).stops(config, strip)).to_list()
    assert trimmed == pytest.approx(0.0, abs=1e-4)

    border_only = np.zeros((8, 8, 4), dtype=np.float32)
    border_only[0, 0] = (GRAY, GRAY, GRAY, 1.0)
    assert settled(Meter(center_weight=1.0).stops(config, border_only)) is NOTHING
    (unweighted,) = settled(Meter(center_weight=0.0).stops(config, border_only)).to_list()
    assert unweighted == pytest.approx(0.0, abs=1e-4)

    split = np.full((4, 4, 3), GRAY * 2.0, dtype=np.float32)
    split[:, :2] = GRAY / 2.0
    (left_stop,) = settled(Meter(region=Region(left=0.0, right=0.5)).stops(config, split)).to_list()
    (right_stop,) = settled(Meter(region=Region(left=0.5, right=1.0)).stops(config, split)).to_list()
    assert left_stop == pytest.approx(1.0, abs=1e-4)
    assert right_stop == pytest.approx(-1.0, abs=1e-4)


# --- [HISTOGRAM_AND_CLIPPING]


def test_histogram_edges_clipping_counts_and_nan_mask_exclusion() -> None:
    """Histogram bins sum to covered pixels, count out-of-range channels, and exclude NaN from masks."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    edges = Histogram.edges()
    assert edges.size == 255 + 256 * 4 + 1
    assert np.all(np.diff(edges) > 0.0)

    plane = np.array(
        [
            [[-0.2, 0.5, 1.2, 1.0], [0.25, 0.25, 0.25, 1.0]],
            [[-5.0, 5.0, 5.0, 0.0], [0.0, 1.0, 2.0, 1.0]],
        ],
        dtype=np.float32,
    )
    hist = settled(Histogram.of(config, plane, clip=Some((0.0, 1.0))))
    assert int(hist.counts.sum()) == 3
    np.testing.assert_array_equal(hist.channels.sum(axis=1), [3, 3, 3])
    (clipped,) = hist.clipped.to_list()
    np.testing.assert_array_equal(clipped[0], [1, 0, 0])
    np.testing.assert_array_equal(clipped[1], [0, 1, 2])

    probe = np.array([-1.0, 0.0, 0.5, 1.0, 16.0, np.nan, np.inf], dtype=np.float64)
    all_mask = Histogram.mask(probe, 0, edges.size)
    assert all_mask.tolist() == [True, True, True, True, True, False, True]


@pytest.mark.parametrize("dtype", [np.uint8, np.uint16])
def test_clipping_flags_endpoint_codes_on_covered_pixels_only(dtype: type[np.uint8 | np.uint16]) -> None:
    """Clipping marks exact 0 and dtype max on covered pixels while ignoring transparent pixels."""
    top = int(np.iinfo(dtype).max)
    mid = top // 2
    codes = np.array(
        [
            [[0, mid, top, top], [mid, mid, mid, top]],
            [[0, 0, top, 0], [0, 0, 0, 1]],
        ],
        dtype=dtype,
    )
    clip = Clipping.of(codes)
    assert clip.low.tolist() == [[True, False], [False, True]]
    assert clip.high.tolist() == [[True, False], [False, False]]
    assert clip.low_channels[0, 0].tolist() == [True, False, False]
    assert clip.high_channels[0, 0].tolist() == [False, False, True]


# --- [BANDS_AND_CHROMATICITY]


def test_bands_detects_stepped_false_color_view_and_returns_nothing_for_continuous_view() -> None:
    """Stepped false-color views return their discrete colors and stop edges; smooth views return NOTHING."""
    default_cfg = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    smooth = DisplayView(display="sRGB - Display", view="Un-tone-mapped")
    assert settled(Bands.of(default_cfg, smooth, (-4.0, 4.0))) is NOTHING

    step_cfg = PyOpenColorIO.Config()
    step_cfg.setVersion(2, 0)
    scene = PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_SCENE, name="lin_rec709_scene")
    display = PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_DISPLAY, name="sRGB - Display")
    step_cfg.addColorSpace(scene)
    step_cfg.addColorSpace(display)
    step_cfg.setRole(PyOpenColorIO.ROLE_SCENE_LINEAR, "lin_rec709_scene")

    palette = np.array([[0.0, 0.0, 0.2], [0.2, 0.5, 0.2], [0.7, 0.7, 0.1], [1.0, 0.1, 0.1]], dtype=np.float32)
    lut = PyOpenColorIO.Lut1DTransform(length=256)
    lut.setData(np.repeat(palette, 64, axis=0).reshape(-1))
    shaper = PyOpenColorIO.AllocationTransform(allocation=PyOpenColorIO.ALLOCATION_LG2, vars=[-4.0, 4.0])
    vt = PyOpenColorIO.ViewTransform(PyOpenColorIO.REFERENCE_SPACE_SCENE, name="FalseColor", fromReference=PyOpenColorIO.GroupTransform([shaper, lut]))
    step_cfg.addViewTransform(vt)
    step_cfg.addDisplayView(display="sRGB - Display", view="FalseColor", viewTransform="FalseColor", displayColorSpaceName="sRGB - Display")

    (bands,) = settled(Bands.of(step_cfg, DisplayView(display="sRGB - Display", view="FalseColor"), (-4.0, 4.0))).to_list()
    assert bands.colors.shape == (4, 3)
    assert bands.edges.shape == (3,)
    assert np.all(np.diff(bands.edges) > 0.0)


def test_chromaticity_bins_d65_gray_and_reports_working_and_optional_display_primaries() -> None:
    """Neutral Rec.709 pixels accumulate at D65 xy; Raw data view omits display chromaticities."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    plane = np.full((3, 4, 4), (0.5, 0.5, 0.5, 1.0), dtype=np.float32)
    plane[0, 0, 3] = 0.0
    extent = colorimetry.diagram_extent()

    shown = settled(Chromaticity.of(config, plane, DisplayView(display="sRGB - Display", view="Un-tone-mapped"), (80, 90), extent))
    assert float(shown.trace.sum()) == 11.0
    assert shown.display.is_some()
    np.testing.assert_allclose(shown.working[3], [0.3127, 0.3290], atol=2e-4)
    peak_x, peak_y = np.unravel_index(int(np.argmax(shown.trace)), shown.trace.shape)
    assert abs((peak_x + 0.5) / 80 * float(extent[0]) - 0.3127) < 0.02
    assert abs((peak_y + 0.5) / 90 * float(extent[1]) - 0.3290) < 0.02

    raw_chrom = settled(Chromaticity.of(config, plane, DisplayView(display="sRGB - Display", view="Raw"), (80, 90), extent))
    assert raw_chrom.display is NOTHING
