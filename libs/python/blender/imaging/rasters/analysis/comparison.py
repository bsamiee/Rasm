"""Signal, structural (exact box-window SSIM), perceptual (float32 OIIO FLIP), and signed difference-plate comparison of image planes."""

from collections.abc import Iterable, Mapping
from enum import auto, IntEnum
from functools import partial
import math
from types import MappingProxyType
from typing import ClassVar, Self

from expression import Error, NOTHING, Ok, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO
from scipy.ndimage import uniform_filter

from rasm.rasters.analysis.metering import Reach
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, BT709_XYZ_TO_RGB
from rasm.rasters.color.processors import color_space, GRAY, hdr, matrix, processor, WorkingSpace, xyz
from rasm.rasters.errors import RasterReason
from rasm.rasters.files.buffers import applied, checked, pixels
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Frozen, NonNegative

# --- [TYPES] ----------------------------------------------------------------------------


class Severity(IntEnum):
    """Comparison grade in severity order."""

    PASS = 0
    ADVISORY = auto()
    UNMEASURED = auto()
    REFUSE = auto()


class Metric(IntEnum):
    """Measured axis."""

    MEAN_ERROR = 1
    RMS_ERROR = 2
    MAX_ERROR = 3
    PSNR = 4
    NRMSE = 5
    FLIP = 6
    SSIM = 7

    def holds(self, value: float, threshold: float) -> bool:
        """Whether a measure meets a threshold, higher passing for similarity and lower for error."""
        return value >= threshold if self in {Metric.PSNR, Metric.SSIM} else value <= threshold


# --- [MODELS] ---------------------------------------------------------------------------


class Threshold(msgspec.Struct, frozen=True, kw_only=True):
    """Advisory and refusal thresholds of an axis."""

    metric: Metric
    advisory: NonNegative
    refuse: NonNegative

    def graded(self, measures: Mapping[Metric, float]) -> Severity:
        """Grades axis measure, unmeasured when absent."""
        match measures.get(self.metric):
            case None:
                return Severity.UNMEASURED
            case value:
                return next((severity for severity, threshold in ((Severity.REFUSE, self.refuse), (Severity.ADVISORY, self.advisory)) if not self.metric.holds(value, threshold)), Severity.PASS)


class DifferencePlate(Frozen, frozen=True, kw_only=True, eq=False):
    """Signed difference plate centered at 0.5 gray with explicit or quantile auto-gain."""

    plane: NDArray[numpy.float32]
    gain: float
    reach: Option[Reach] = NOTHING

    @classmethod
    def of(cls, before: NDArray[numpy.float32], after: NDArray[numpy.float32], gain: float | None = None, *, quantile: float = 0.96) -> Outcome[Self]:
        """Builds a signed difference plate `clip(0.5 + gain * (after - before), 0, 1)` over RGB, auto-gained via `Reach` when `gain` is None."""
        match gain:
            case None:
                return Reach.of(before, after, quantile=quantile).map(lambda measured: cls._rendered(before, after, measured.gain, Some(measured)))
            case value if before.shape == after.shape and before.ndim == 3 and before.shape[-1] in {3, 4} and before.size:
                return (
                    Ok(value)
                    .filter_with(lambda resolved: math.isfinite(resolved) and resolved >= 0.0, lambda refused: Fault.of(Reason.INVALID, cls, refused, member="nonnegative finite gain"))
                    .map(lambda resolved: cls._rendered(before, after, resolved, NOTHING))
                )
            case _:
                return Error(Fault.of(RasterReason.SHAPE_MISMATCH, cls, after.shape, member=f"matching nonempty RGB/RGBA shape {before.shape}"))

    @classmethod
    def _rendered(cls, before: NDArray[numpy.float32], after: NDArray[numpy.float32], gain: float, reach: Option[Reach]) -> Self:
        """Builds the signed plate from matching planes and their resolved gain."""
        difference = numpy.clip(0.5 + gain * (after[..., :3] - before[..., :3]), 0.0, 1.0)
        plate = numpy.concatenate((difference, numpy.maximum(before[..., 3:], after[..., 3:])), axis=-1) if before.shape[-1] == 4 else difference
        return cls(plane=numpy.ascontiguousarray(plate, dtype=numpy.float32), gain=gain, reach=reach)


class Comparison(Frozen, frozen=True, kw_only=True, eq=False):
    """Metric measures, difference planes, and SSIM map."""

    structural_window: ClassVar[int] = 7
    measures: Mapping[Metric, float]
    difference: NDArray[numpy.float32]
    perceptual: NDArray[numpy.float32]
    structural: Option[NDArray[numpy.float64]]

    @classmethod
    def of(cls, reference: NDArray[numpy.float32], test: NDArray[numpy.float32], config: PyOpenColorIO.Config, colorspace: WorkingSpace | str, *, data_range: float) -> Outcome["Comparison"]:
        """Compares equal RGB or associated RGBA planes with peak code range for PSNR and box-window SSIM, and measures float32 FLIP in Rec.709."""
        match test.shape:
            case (height, width, 3 | 4) if test.shape == reference.shape and height and width:
                pass
            case shape:
                return Error(Fault.of(Reason.OUTSIDE, cls, shape, member=f"nonempty RGB or RGBA planes of the reference shape {reference.shape}"))
        if not math.isfinite(data_range) or data_range <= 0.0:
            return Error(Fault.of(Reason.INVALID, cls, data_range, member="positive finite code range"))
        first, second = OpenImageIO.ImageBuf(reference[..., :3]), OpenImageIO.ImageBuf(test[..., :3])

        @numpy.errstate(divide="ignore", invalid="ignore")
        def measured(signal: OpenImageIO.CompareResults, difference: NDArray[numpy.float32], flip: NDArray[numpy.float32]) -> Comparison:
            ref_rgb, tst_rgb = reference[..., :3], test[..., :3]
            normalized = nrmse(ref_rgb, tst_rgb)
            side = min(cls.structural_window, height, width)
            window = side - 1 + side % 2
            structural = Some(box_ssim(ref_rgb, tst_rgb, data_range=data_range, win_size=window)) if window >= 3 else NOTHING
            measures = {
                Metric.MEAN_ERROR: signal.meanerror,
                Metric.RMS_ERROR: signal.rms_error,
                Metric.MAX_ERROR: signal.maxerror,
                Metric.PSNR: 20.0 * (math.log10(data_range) - math.log10(signal.rms_error)) if signal.rms_error > 0.0 else math.inf,
                **({Metric.NRMSE: normalized} if math.isfinite(normalized) else {}),
                Metric.FLIP: float(flip.mean(dtype=numpy.float64)),
                **dict(structural.map(lambda answer: (Metric.SSIM, float(answer[0]))).to_list()),
            }
            return cls(measures=MappingProxyType(measures), difference=difference, perceptual=flip, structural=structural.map(lambda answer: answer[1]))

        def perceptual(space: PyOpenColorIO.ColorSpace) -> Outcome[NDArray[numpy.float32]]:
            high_range = space.getReferenceSpaceType() == PyOpenColorIO.REFERENCE_SPACE_SCENE or hdr(space)
            return (
                xyz(config, space.getName())
                .map(lambda transform: PyOpenColorIO.GroupTransform([transform, matrix(BT709_XYZ_TO_RGB)]))
                .bind(partial(processor, config))
                .bind(partial(flipped, reference, test, high_range=high_range))
            )

        return combined(
            measured,
            Ok(OpenImageIO.ImageBufAlgo.compare(first, second, math.inf, math.inf)).filter_with(
                lambda result: not result.error, lambda _: Fault.of(Reason.FAILED, f"comparison of {reference.shape} planes", OpenImageIO.geterror())
            ),
            checked(OpenImageIO.ImageBufAlgo.absdiff(first, second)).bind(pixels),
            color_space(config, colorspace)
            .map_error(lambda _: Fault.of(Reason.ABSENT, config.getName() or config, member=colorspace))
            .filter_with(lambda space: not space.isData(), lambda space: Fault.of(Reason.INVALID, space.getName(), member="RGB colorspace"))
            .bind(perceptual),
        )

    def severity(self, bars: Iterable[Threshold]) -> Severity:
        """Returns worst grade across thresholds."""
        return max((bar.graded(self.measures) for bar in bars), default=Severity.PASS)


# --- [OPERATIONS] -----------------------------------------------------------------------


def nrmse(reference: NDArray[numpy.float32], test: NDArray[numpy.float32]) -> float:
    """Computes Euclidean-normalized root-mean-square error between equal-shape planes."""
    diff = test.astype(numpy.float64) - reference.astype(numpy.float64)
    return float(numpy.sqrt(numpy.mean(diff * diff, dtype=numpy.float64)) / numpy.sqrt(numpy.mean(reference.astype(numpy.float64) ** 2, dtype=numpy.float64)))


def box_ssim(reference: NDArray[numpy.float32], test: NDArray[numpy.float32], *, data_range: float, win_size: int) -> tuple[float, NDArray[numpy.float64]]:
    """Computes exact box-window SSIM matching `skimage.metrics.structural_similarity(use_sample_covariance=True)` per channel via `scipy.ndimage.uniform_filter`."""
    c1 = (0.01 * data_range) ** 2
    c2 = (0.03 * data_range) ** 2
    area = win_size * win_size
    cov_norm = area / (area - 1.0)
    pad = (win_size - 1) // 2

    def measured(first: NDArray[numpy.float32], second: NDArray[numpy.float32]) -> NDArray[numpy.float64]:
        x, y = first.astype(numpy.float64), second.astype(numpy.float64)
        mean_x, mean_y = uniform_filter(x, size=win_size), uniform_filter(y, size=win_size)
        square_x, square_y, product = mean_x * mean_x, mean_y * mean_y, mean_x * mean_y
        variance = cov_norm * (uniform_filter(x * x, size=win_size) + uniform_filter(y * y, size=win_size) - square_x - square_y)
        covariance = cov_norm * (uniform_filter(x * y, size=win_size) - product)
        return ((2.0 * product + c1) * (2.0 * covariance + c2)) / ((square_x + square_y + c1) * (variance + c2))

    if reference.ndim == 3:
        ssim_map = numpy.empty(reference.shape, dtype=numpy.float64)
        for first, second, destination in zip(numpy.moveaxis(reference, -1, 0), numpy.moveaxis(test, -1, 0), numpy.moveaxis(ssim_map, -1, 0), strict=True):
            destination[...] = measured(first, second)
    else:
        ssim_map = measured(reference, test)
    cropped = ssim_map[pad:-pad, pad:-pad] if pad > 0 else ssim_map
    return float(cropped.mean()), ssim_map


def flipped(reference: NDArray[numpy.float32], test: NDArray[numpy.float32], built: PyOpenColorIO.Processor, /, *, high_range: bool) -> Outcome[NDArray[numpy.float32]]:
    """Measures both planes directly in float32 linear Rec.709 with OpenImageIO FLIP and exposure limits from the observed HDR peak."""
    cpu = built.getDefaultCPUProcessor()
    is_noop = cpu.isNoOp()
    first, second = (numpy.ascontiguousarray((plane if is_noop else applied(cpu, plane))[..., :3], dtype=numpy.float32) for plane in (reference, test))
    luminance = numpy.asarray(BT709_RGB_TO_XYZ[1], dtype=numpy.float32)
    peak = max(float(numpy.nanmax(plane @ luminance, initial=GRAY)) for plane in (first, second)) if high_range else GRAY
    return checked(OpenImageIO.ImageBufAlgo.FLIP_diff(OpenImageIO.ImageBuf(first), OpenImageIO.ImageBuf(second), hdr=int(high_range), maxluminance=peak, medianluminance=GRAY)).bind(pixels)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Comparison", "DifferencePlate", "Metric", "Severity", "Threshold", "box_ssim", "nrmse"]
