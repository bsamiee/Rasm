"""Differences between images against NVIDIA's FLIP and closed forms."""

import math

from flip_evaluator import evaluate
import numpy
import PyOpenColorIO
import pytest

from rasm.rasters.analysis.comparison import box_ssim, Comparison, Metric, Severity, Threshold
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("colorspace", ["sRGB - Display", "Display P3 - Display"])
def test_display_flip_agrees_with_nvidia_for_different_encodings(ocio_config: PyOpenColorIO.Config, colorspace: str) -> None:
    """The same display colors yield NVIDIA's reference LDR map in two input gamut encodings."""
    before = numpy.full((9, 13, 3), (0.16, 0.3, 0.61), dtype=numpy.float32)
    after = before.copy()
    after[:, 6:] = (0.62, 0.36, 0.19)
    error, mean, _ = evaluate(before, after, "LDR", applyMagma=False)
    assert isinstance(error, numpy.ndarray)
    assert isinstance(mean, float)
    encoding = ocio_config.getProcessor("sRGB - Display", colorspace).getDefaultCPUProcessor()
    encoding.applyRGB(before)
    encoding.applyRGB(after)
    compared = settled(Comparison.of(before, after, ocio_config, colorspace, data_range=1.0))
    numpy.testing.assert_allclose(compared.perceptual, error, atol=2e-3, rtol=0.0)
    assert compared.measures[Metric.FLIP] == pytest.approx(mean, abs=2e-4)


def test_constant_channel_errors_have_analytic_signal_metrics(ocio_config: PyOpenColorIO.Config) -> None:
    """RGB errors of 1/8, 0 and 1/4 yield closed-form error and similarity measures."""
    before = numpy.full((3, 3, 4), 0.5, dtype=numpy.float32)
    after = numpy.full((3, 3, 4), (0.625, 0.5, 0.25, 1.0), dtype=numpy.float32)
    compared = settled(Comparison.of(before, after, ocio_config, "sRGB - Display", data_range=1.0))
    rms = math.sqrt(5 / 192)
    expected = {Metric.MEAN_ERROR: 0.125, Metric.RMS_ERROR: rms, Metric.MAX_ERROR: 0.25, Metric.NRMSE: 2 * rms, Metric.SSIM: (100016 / 102516 + 1 + 10004 / 12504) / 3}
    assert {metric: compared.measures[metric] for metric in expected} == pytest.approx(expected)


def test_structural_similarity_takes_the_sample_variance_of_its_window() -> None:
    """One lit pixel of nine has a mean of 1/18 and a sample variance of 1/36."""
    impulse = numpy.zeros((3, 3), dtype=numpy.float32)
    impulse[1, 1] = 0.5
    score, _ = box_ssim(numpy.zeros_like(impulse), impulse, data_range=1.0, win_size=3)
    assert score == pytest.approx((0.01**2 / ((1 / 18) ** 2 + 0.01**2)) * (0.03**2 / (1 / 36 + 0.03**2)), abs=1e-12)


def test_perceptual_difference_accounts_for_alpha_in_linear_light(ocio_config: PyOpenColorIO.Config) -> None:
    """Quarter-coverage white and opaque sRGB 0.5371 cover the same light over black."""
    before = numpy.full((9, 13, 4), 0.25, dtype=numpy.float32)
    after = numpy.full((9, 13, 4), (0.53709873, 0.53709873, 0.53709873, 1.0), dtype=numpy.float32)
    compared = settled(Comparison.of(before, after, ocio_config, "sRGB - Display", data_range=1.0))
    numpy.testing.assert_allclose(compared.perceptual, 0.0, atol=5e-4, rtol=0.0)


@pytest.mark.parametrize("colorspace, original, edited", [("ACEScg", 100.0, 120.0), ("Rec.2100-PQ - Display", 0.85, 0.9)])
def test_perceptual_difference_resolves_highlights_above_reference_white(ocio_config: PyOpenColorIO.Config, colorspace: str, original: float, edited: float) -> None:
    """An exposure chosen for white alone clips both highlights to the same color and reports none."""
    before, after = (numpy.full((9, 13, 3), value, dtype=numpy.float32) for value in (original, edited))
    assert settled(Comparison.of(before, after, ocio_config, colorspace, data_range=1.0)).measures[Metric.FLIP] > 0.0


@pytest.mark.parametrize("width, space, reason", [(5, "sRGB - Display", Reason.OUTSIDE), (4, "NoSuchSpace", Reason.ABSENT), (4, "Raw", Reason.INVALID)])
def test_incomparable_images_refuse(ocio_config: PyOpenColorIO.Config, width: int, space: str, reason: Reason) -> None:
    """Shape, missing encoding, and data encoding failures are distinct."""
    a, b = (numpy.full((4, w, 3), 0.5, dtype=numpy.float32) for w in (4, width))
    refused(Comparison.of(a, b, ocio_config, space, data_range=1.0), reason)


@pytest.mark.parametrize(
    "bar, values", [(Threshold(metric=Metric.RMS_ERROR, advisory=0.1, refuse=0.2), (0.1, 0.15, 0.25)), (Threshold(metric=Metric.SSIM, advisory=0.95, refuse=0.9), (0.95, 0.92, 0.85))]
)
def test_an_error_fails_above_its_threshold_and_a_similarity_below(bar: Threshold, values: tuple[float, float, float]) -> None:
    """A measure a picture lacks never counts as passed."""
    assert [bar.graded({bar.metric: value}) for value in values] == [Severity.PASS, Severity.ADVISORY, Severity.REFUSE]
    assert bar.graded({}) is Severity.UNMEASURED
