"""Independent signal and perceptual controls for image comparison."""

from collections.abc import Callable
from contextvars import Context
import copy
from functools import partial
import math

from expression import NOTHING
from flip_evaluator import evaluate
import numpy
import PyOpenColorIO
import pytest

from rasm.imaging.analysis.comparison import box_ssim, Comparison, DifferencePlate, Metric, Severity, Threshold
from rasm.imaging.color.processors import DisplayView
from rasm.records.faults import Reason
from rasm.testing.arrays import synthetic_hdr_grid
from rasm.testing.bench import clear_type_lookup_cache, memory_footprint, memory_footprint_budget
from rasm.testing.outcomes import refused, settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_BUDGET_MIB = 64
_BOUNDED = (
    pytest.param(50, id="peak", marks=pytest.mark.limit_memory(f"{_BUDGET_MIB} MB")),
    pytest.param(50, id="objects", marks=pytest.mark.limit_leaked_objects(filter_fn=lambda value: isinstance(value, Comparison | numpy.ndarray))),
)

# --- [OPERATIONS] -----------------------------------------------------------------------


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


def test_constant_channel_errors_have_analytic_signal_metrics(ocio_config: PyOpenColorIO.Config) -> None:
    """RGB errors of 1/8, 0 and 1/4 yield closed-form error and similarity measures."""
    before = numpy.full((3, 3, 4), 0.5, dtype=numpy.float32)
    after = numpy.full((3, 3, 4), (0.625, 0.5, 0.25, 1.0), dtype=numpy.float32)
    compared = settled(Comparison.of(before, after, ocio_config, "sRGB - Display", data_range=1.0))
    numpy.testing.assert_array_equal(compared.difference, numpy.broadcast_to([0.125, 0.0, 0.25], (3, 3, 3)))
    rms = math.sqrt(5 / 192)
    expected = {Metric.MEAN_ERROR: 0.125, Metric.RMS_ERROR: rms, Metric.MAX_ERROR: 0.25, Metric.NRMSE: 2 * rms, Metric.SSIM: (100016 / 102516 + 1 + 10004 / 12504) / 3}
    assert {metric: compared.measures[metric] for metric in expected} == pytest.approx(expected)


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


def test_untagged_view_uses_the_display_encoding_when_only_raw_is_active(ocio_config: PyOpenColorIO.Config) -> None:
    """Raw is an OCIO data view even when the display has an encoding in its inactive views."""
    config = copy.deepcopy(ocio_config)
    config.setActiveViews("Raw")
    display = "sRGB - Display"
    assert config.getDefaultView(display) == "Raw"
    view = DisplayView(display=display, view="Raw")
    (encoding,) = view.display_colorspace(config).to_list()
    assert encoding.getName() == display


@pytest.mark.parametrize("width, space, reason", [(5, "sRGB - Display", Reason.OUTSIDE), (4, "NoSuchSpace", Reason.ABSENT), (4, "Raw", Reason.INVALID)])
def test_incomparable_images_refuse(ocio_config: PyOpenColorIO.Config, width: int, space: str, reason: Reason) -> None:
    """Shape, missing encoding, and data encoding failures are distinct."""
    a, b = (numpy.full((4, w, 3), 0.5, dtype=numpy.float32) for w in (4, width))
    assert len(refused(Comparison.of(a, b, ocio_config, space, data_range=1.0), reason)) == 1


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
    """DifferencePlate maps equal pixels to 0.5 gray and scales signed deltas symmetrically under fixed or quantile auto-gain."""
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
    (reach,) = auto.reach.to_list()
    assert reach.peak == pytest.approx(0.25, abs=1e-6)
    assert auto.gain == pytest.approx(reach.gain)

    gray_score, gray_map = box_ssim(before[..., 0], after[..., 0], data_range=1.0, win_size=3)
    assert gray_map.shape == (4, 4)
    assert 0.0 < gray_score < 1.0


# --- [MEMORY]


@pytest.fixture
def compare(ocio_config: PyOpenColorIO.Config) -> Callable[[], Comparison]:
    """Builds a 640x360 plate pair whose right half loses a tenth of its red, and warms the footprint reader and the comparison outside the tracked body."""
    memory_footprint()
    reference = synthetic_hdr_grid(360, 640, channels=3, gain=1.0, seed=42)
    edited = reference * numpy.where((numpy.arange(640) >= 320)[:, None] & (numpy.arange(3) == 0), numpy.float32(0.9), numpy.float32(1.0))
    evaluated = partial(Comparison.of, reference, edited, ocio_config, "Display P3 - Display", data_range=1.0)
    settled(evaluated())
    return lambda: settled(evaluated())


@pytest.mark.parametrize("repetitions", _BOUNDED)
def test_comparisons_stay_inside_five_working_sets_and_keep_nothing(compare: Callable[[], Comparison], repetitions: int) -> None:
    """Repeated comparisons stay within five working sets and release their results and image planes."""
    with memory_footprint_budget(_BUDGET_MIB * 1024**2, settle=clear_type_lookup_cache):
        assert all(0.0 < Context().run(compare).measures[Metric.FLIP] < 1.0 for _ in range(repetitions))
