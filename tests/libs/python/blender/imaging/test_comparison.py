"""Independent signal and perceptual controls for image comparison."""

import math

from flip_evaluator import evaluate
import numpy as np
import PyOpenColorIO
import pytest

from rasm_imaging import Comparison, DisplayView, Metric
from rasm_testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.parametrize("colorspace", ["sRGB - Display", "Display P3 - Display"])
def test_display_flip_agrees_with_nvidia_for_different_encodings(colorspace: str) -> None:
    """The same display colors yield NVIDIA's reference LDR map in two input gamut encodings."""
    before = np.full((9, 13, 3), (0.16, 0.3, 0.61), dtype=np.float32)
    after = before.copy()
    after[:, 6:] = (0.62, 0.36, 0.19)
    error, mean, _ = evaluate(before, after, "LDR", applyMagma=False)
    assert isinstance(error, np.ndarray)
    assert isinstance(mean, float)
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    encoding = config.getProcessor("sRGB - Display", colorspace).getDefaultCPUProcessor()
    display_before, display_after = before.copy(), after.copy()
    encoding.applyRGB(display_before)
    encoding.applyRGB(display_after)
    compared = settled(Comparison.of(display_before, display_after, config, colorspace, data_range=1.0))
    np.testing.assert_allclose(compared.perceptual, error, atol=2e-3, rtol=0.0)
    assert compared.measures[Metric.FLIP] == pytest.approx(mean, abs=2e-4)
    np.testing.assert_allclose(compared.difference, np.abs(display_before - display_after), atol=1e-7, rtol=0.0)


def test_constant_channel_errors_have_analytic_signal_metrics() -> None:
    """RGB errors of 1/8, 0 and 1/4 yield closed-form error and similarity measures."""
    before = np.full((3, 3, 4), 0.5, dtype=np.float32)
    after = np.full((3, 3, 4), (0.625, 0.5, 0.25, 1.0), dtype=np.float32)
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    compared = settled(Comparison.of(before, after, config, "sRGB - Display", data_range=1.0))
    np.testing.assert_array_equal(compared.difference, np.broadcast_to([0.125, 0.0, 0.25], (3, 3, 3)))
    expected_rms = math.sqrt(5 / 192)
    assert compared.measures[Metric.MEAN_ERROR] == pytest.approx(0.125)
    assert compared.measures[Metric.RMS_ERROR] == pytest.approx(expected_rms)
    assert compared.measures[Metric.MAX_ERROR] == pytest.approx(0.25)
    assert compared.measures[Metric.NRMSE] == pytest.approx(2.0 * expected_rms)
    assert compared.measures[Metric.SSIM] == pytest.approx((100016 / 102516 + 1 + 10004 / 12504) / 3)


def test_perceptual_difference_accounts_for_alpha_in_linear_light() -> None:
    """Quarter-coverage white and opaque sRGB 0.5371 cover the same light over black."""
    before = np.full((9, 13, 4), 0.25, dtype=np.float32)
    after = np.full((9, 13, 4), (0.53709873, 0.53709873, 0.53709873, 1.0), dtype=np.float32)
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    compared = settled(Comparison.of(before, after, config, "sRGB - Display", data_range=1.0))
    assert compared.measures[Metric.MEAN_ERROR] == pytest.approx(0.28709873)
    np.testing.assert_allclose(compared.perceptual, 0.0, atol=5e-4, rtol=0.0)


@pytest.mark.parametrize("colorspace, original, edited", [("ACEScg", 100.0, 120.0), ("Rec.2100-PQ - Display", 0.85, 0.9)])
def test_perceptual_difference_resolves_highlights_above_reference_white(colorspace: str, original: float, edited: float) -> None:
    """HDR exposure selection preserves errors above a two-times-reference-white peak."""
    before, after = (np.full((9, 13, 3), value, dtype=np.float32) for value in (original, edited))
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    compared = settled(Comparison.of(before, after, config, colorspace, data_range=1.0))
    assert compared.measures[Metric.FLIP] > 0.0


def test_untagged_view_uses_the_display_encoding_when_only_raw_is_active() -> None:
    """Raw is an OCIO data view even when the display has an encoding in its inactive views."""
    config = PyOpenColorIO.Config.CreateFromBuiltinConfig("ocio://default")
    config.setActiveViews("Raw")
    display = "sRGB - Display"
    assert config.getDefaultView(display) == "Raw"
    view = DisplayView(display=display, view="Raw")
    (encoding,) = view.display_colorspace(config).to_list()
    assert encoding.getName() == display
