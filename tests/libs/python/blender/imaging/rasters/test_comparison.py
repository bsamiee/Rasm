"""Independent signal and perceptual controls for image comparison."""

import math

from expression import NOTHING
from flip_evaluator import evaluate
import numpy
import PyOpenColorIO
import pytest

from rasm.rasters.analysis.comparison import box_ssim, Comparison, DifferencePlate, Metric, Severity, Threshold
from rasm.rasters.color.viewing import DisplayView
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [PERCEPTUAL]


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
    display_before, display_after = before.copy(), after.copy()
    encoding.applyRGB(display_before)
    encoding.applyRGB(display_after)
    compared = settled(Comparison.of(display_before, display_after, ocio_config, colorspace, data_range=1.0))
    numpy.testing.assert_allclose(compared.perceptual, error, atol=2e-3, rtol=0.0)
    assert compared.measures[Metric.FLIP] == pytest.approx(mean, abs=2e-4)
    numpy.testing.assert_allclose(compared.difference, numpy.abs(display_before - display_after), atol=1e-7, rtol=0.0)


def test_perceptual_difference_accounts_for_alpha_in_linear_light(ocio_config: PyOpenColorIO.Config) -> None:
    """Quarter-coverage white and opaque sRGB 0.5371 cover the same light over black."""
    before = numpy.full((9, 13, 4), 0.25, dtype=numpy.float32)
    after = numpy.full((9, 13, 4), (0.53709873, 0.53709873, 0.53709873, 1.0), dtype=numpy.float32)
    compared = settled(Comparison.of(before, after, ocio_config, "sRGB - Display", data_range=1.0))
    assert compared.measures[Metric.MEAN_ERROR] == pytest.approx(0.28709873)
    numpy.testing.assert_allclose(compared.perceptual, 0.0, atol=5e-4, rtol=0.0)


@pytest.mark.parametrize("colorspace, original, edited", [("ACEScg", 100.0, 120.0), ("Rec.2100-PQ - Display", 0.85, 0.9)])
def test_perceptual_difference_resolves_highlights_above_reference_white(ocio_config: PyOpenColorIO.Config, colorspace: str, original: float, edited: float) -> None:
    """HDR exposure selection preserves errors above a two-times-reference-white peak."""
    before, after = (numpy.full((9, 13, 3), value, dtype=numpy.float32) for value in (original, edited))
    compared = settled(Comparison.of(before, after, ocio_config, colorspace, data_range=1.0))
    assert compared.measures[Metric.FLIP] > 0.0


def test_untagged_view_uses_the_display_encoding_when_only_raw_is_active(raw_display_config: PyOpenColorIO.Config) -> None:
    """Raw is an OCIO data view even when the display has an encoding in its inactive views."""
    display = "sRGB - Display"
    assert raw_display_config.getDefaultView(display) == "Raw"
    view = DisplayView(display=display, view="Raw")
    (encoding,) = view.display_colorspace(raw_display_config).to_list()
    assert encoding.getName() == display


@pytest.mark.parametrize("width, space, reason", [(5, "sRGB - Display", Reason.OUTSIDE), (4, "NoSuchSpace", Reason.ABSENT), (4, "Raw", Reason.INVALID)])
def test_incomparable_images_refuse(ocio_config: PyOpenColorIO.Config, width: int, space: str, reason: Reason) -> None:
    """Shape, missing encoding, and data encoding failures are distinct."""
    a, b = (numpy.full((4, w, 3), 0.5, dtype=numpy.float32) for w in (4, width))
    assert len(refused(Comparison.of(a, b, ocio_config, space, data_range=1.0), reason)) == 1


# --- [SIGNAL]


def test_constant_channel_errors_have_analytic_signal_metrics(ocio_config: PyOpenColorIO.Config) -> None:
    """RGB errors of 1/8, 0 and 1/4 yield closed-form error and similarity measures."""
    before = numpy.full((3, 3, 4), 0.5, dtype=numpy.float32)
    after = numpy.full((3, 3, 4), (0.625, 0.5, 0.25, 1.0), dtype=numpy.float32)
    compared = settled(Comparison.of(before, after, ocio_config, "sRGB - Display", data_range=1.0))
    numpy.testing.assert_array_equal(compared.difference, numpy.broadcast_to([0.125, 0.0, 0.25], (3, 3, 3)))
    rms = math.sqrt(5 / 192)
    expected = {Metric.MEAN_ERROR: 0.125, Metric.RMS_ERROR: rms, Metric.MAX_ERROR: 0.25, Metric.NRMSE: 2 * rms, Metric.SSIM: (100016 / 102516 + 1 + 10004 / 12504) / 3}
    assert {metric: compared.measures[metric] for metric in expected} == pytest.approx(expected)


def test_tiny_plane_omits_ssim_and_thresholds_grade_error_and_similarity_metrics(ocio_config: PyOpenColorIO.Config) -> None:
    """Planes smaller than 3x3 omit SSIM; Threshold grades lower-better and higher-better metrics."""
    before = numpy.full((2, 2, 3), 0.25, dtype=numpy.float32)
    after = numpy.full((2, 2, 3), 0.5, dtype=numpy.float32)
    compared = settled(Comparison.of(before, after, ocio_config, "sRGB - Display", data_range=1.0))
    assert Metric.SSIM not in compared.measures
    assert compared.structural is NOTHING
    assert compared.measures[Metric.RMS_ERROR] == pytest.approx(0.25)

    rms_bar = Threshold(metric=Metric.RMS_ERROR, advisory=0.1, refuse=0.2)
    ssim_bar = Threshold(metric=Metric.SSIM, advisory=0.95, refuse=0.9)
    assert all(
        tuple(bar.graded({bar.metric: value}) for value in values) == (Severity.PASS, Severity.ADVISORY, Severity.REFUSE)
        for bar, values in ((rms_bar, (0.1, 0.15, 0.25)), (ssim_bar, (0.95, 0.92, 0.85)))
    )
    assert ssim_bar.graded({}) is Severity.UNMEASURED
    assert compared.severity(()) is Severity.PASS
    assert compared.severity((ssim_bar, rms_bar)) is Severity.REFUSE


def test_difference_plate_centers_around_half_gray_with_fixed_and_auto_gain() -> None:
    """Equal pixels lie at half gray with signed differences around it, by default at the gain that shows their quantile at full strength, and the hotspot finds the largest."""
    before = numpy.full((4, 4, 4), (0.3, 0.3, 0.3, 1.0), dtype=numpy.float32)
    after = before.copy()
    after[1, 2, 0] = 0.55
    after[2, 1, 2] = 0.05

    fixed = settled(DifferencePlate.of(before, after, gain=2.0))
    assert fixed.gain == pytest.approx(2.0)
    assert fixed.plane[0, 0, 0] == pytest.approx(0.5, abs=1e-6)
    assert fixed.plane[1, 2, 0] == pytest.approx(1.0, abs=1e-6)
    assert fixed.plane[2, 1, 2] == pytest.approx(0.0, abs=1e-6)
    numpy.testing.assert_array_equal(fixed.plane[..., 3], before[..., 3])

    auto = settled(DifferencePlate.of(before, after))
    assert (auto.peak, auto.gain) == pytest.approx((0.25, 2.0), abs=1e-6)
    numpy.testing.assert_allclose(auto.plane, fixed.plane, atol=1e-6)

    neutral = numpy.full((8, 8, 4), (0.5, 0.5, 0.5, 1.0), dtype=numpy.float32)
    spark = neutral.copy()
    spark[2, 5, :3] = (0.9, 0.5, 0.5)
    located = settled(DifferencePlate.of(neutral, spark))
    assert located.peak == pytest.approx(0.4, abs=1e-6)
    assert located.hotspot == pytest.approx((5.5 / 8, 1.0 - 2.5 / 8), abs=1e-6)


def test_structural_similarity_takes_the_sample_variance_of_its_window() -> None:
    """One lit pixel of nine has a mean of 1/18 and a sample variance of 1/36."""
    impulse = numpy.zeros((3, 3), dtype=numpy.float32)
    impulse[1, 1] = 0.5
    constant = numpy.zeros_like(impulse)
    score, local = box_ssim(constant, impulse, data_range=1.0, win_size=3)
    mean, variance = 1 / 18, 1 / 36
    expected = (0.01**2 / (mean**2 + 0.01**2)) * (0.03**2 / (variance + 0.03**2))
    assert score == pytest.approx(expected, abs=1e-12)
    assert local[1, 1] == pytest.approx(expected, abs=1e-12)
