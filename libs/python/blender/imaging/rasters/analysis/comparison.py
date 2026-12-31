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

from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, BT709_XYZ_TO_RGB
from rasm.rasters.color.processors import color_space, GRAY, hdr, matrix, processor, WorkingSpace, xyz
from rasm.rasters.files.buffers import applied, checked, map_row_bands, pixels
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import NonNegative
from rasm.records.structs import ArrayRecord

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


class DifferencePlate(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Signed difference of two planes centered at 0.5 gray, its gain, and what the largest channel difference of a covered pixel reaches.

    `magnitude` lies at the asked quantile and `peak` at `hotspot`, a share of the width and height from the bottom left.
    """

    plane: NDArray[numpy.float32]
    gain: float
    magnitude: float
    peak: float
    hotspot: tuple[float, float]

    @classmethod
    def of(cls, before: NDArray[numpy.float32], after: NDArray[numpy.float32], gain: float | None = None, *, quantile: float = 0.96, ceiling: float = 64.0) -> Outcome[Self]:
        """Draws `after` less `before` over RGB, by default with the gain up to `ceiling` that shows the quantile at full strength."""

        def drawn(_: object) -> Self:
            height, width, channels = before.shape
            difference, plate = numpy.empty((height, width)), numpy.empty(before.shape, numpy.float32)

            def measure(rows: "slice[int, int, None]") -> None:
                first, second = before[rows], after[rows]
                largest = numpy.abs(second[..., :3].astype(numpy.float64) - first[..., :3]).max(axis=-1)
                covered = (first[..., 3:] > 0.0).all(axis=-1) & (second[..., 3:] > 0.0).all(axis=-1)
                difference[rows] = numpy.where(covered & numpy.isfinite(largest), largest, numpy.nan)

            map_row_bands(measure, height, 2 * width * channels)
            values = difference[~numpy.isnan(difference)]
            magnitude = float(numpy.quantile(values, quantile, overwrite_input=True)) if values.size else 0.0
            strength = gain if gain is not None else min(ceiling, 0.5 / magnitude) if magnitude > 0.0 else 1.0

            def draw(rows: "slice[int, int, None]") -> None:
                plate[rows][..., :3] = numpy.clip(0.5 + strength * (after[rows][..., :3] - before[rows][..., :3]), 0.0, 1.0)
                plate[rows][..., 3:] = numpy.maximum(before[rows][..., 3:], after[rows][..., 3:])

            map_row_bands(draw, height, 2 * width * channels)
            row, column = divmod(int(numpy.nanargmax(difference)), width) if values.size else (height // 2, width // 2)
            peak = float(difference[row, column]) if values.size else 0.0
            return cls(plane=plate, gain=strength, magnitude=magnitude, peak=peak, hotspot=((column + 0.5) / width, 1.0 - (row + 0.5) / height))

        if not 0.0 < quantile <= 1.0:
            return Error(Fault.of(Reason.OUTSIDE, cls, quantile, member="a quantile above 0 and up to 1"))
        if gain is not None and not (math.isfinite(gain) and gain >= 0.0):
            return Error(Fault.of(Reason.INVALID, cls, gain, member="nonnegative finite gain"))
        return _paired(cls, before, after).map(drawn)


class Comparison(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Metric measures, difference planes, and SSIM map."""

    structural_window: ClassVar[int] = 7

    measures: Mapping[Metric, float]
    difference: NDArray[numpy.float32]
    perceptual: NDArray[numpy.float32]
    structural: Option[NDArray[numpy.float32]]

    @classmethod
    def of(cls, reference: NDArray[numpy.float32], test: NDArray[numpy.float32], config: PyOpenColorIO.Config, colorspace: WorkingSpace | str, *, data_range: float) -> Outcome["Comparison"]:
        """Compares equal RGB or associated RGBA planes with peak code range for PSNR and box-window SSIM, and measures float32 FLIP in Rec.709."""
        if not math.isfinite(data_range) or data_range <= 0.0:
            return Error(Fault.of(Reason.INVALID, cls, data_range, member="positive finite code range"))
        match _paired(cls, reference, test):
            case Error() as refused:
                return refused
            case Ok():
                height, width = reference.shape[:2]
        first, second = OpenImageIO.ImageBuf(reference[..., :3]), OpenImageIO.ImageBuf(test[..., :3])

        @numpy.errstate(divide="ignore", invalid="ignore")
        def measured(signal: OpenImageIO.CompareResults, difference: NDArray[numpy.float32], flip: NDArray[numpy.float32]) -> Comparison:
            signal_level = numpy.sqrt(numpy.einsum("ijk,ijk->", reference[..., :3], reference[..., :3], dtype=numpy.float64) / (3 * height * width))
            normalized = float(signal.rms_error / signal_level)
            side = min(cls.structural_window, height, width)
            window = side - 1 + side % 2
            structural = Some(box_ssim(reference[..., :3], test[..., :3], data_range=data_range, win_size=window)) if window >= 3 else NOTHING
            measures = {
                Metric.MEAN_ERROR: signal.meanerror,
                Metric.RMS_ERROR: signal.rms_error,
                Metric.MAX_ERROR: signal.maxerror,
                Metric.PSNR: 20.0 * (math.log10(data_range) - math.log10(signal.rms_error)) if signal.rms_error > 0.0 else math.inf,
                **({Metric.NRMSE: normalized} if math.isfinite(normalized) else {}),
                Metric.FLIP: float(flip.mean(dtype=numpy.float64)),
                **dict(structural.map(lambda answer: (Metric.SSIM, answer[0])).to_list()),
            }
            return cls(measures=MappingProxyType(measures), difference=difference, perceptual=flip, structural=structural.map(lambda answer: answer[1]))

        return combined(
            Ok(OpenImageIO.ImageBufAlgo.compare(first, second, math.inf, math.inf)).filter_with(
                lambda result: not result.error, lambda _: Fault.of(Reason.FAILED, f"comparison of {reference.shape} planes", OpenImageIO.geterror())
            ),
            checked(OpenImageIO.ImageBufAlgo.absdiff(first, second)).bind(pixels),
            perceptual_difference(reference, test, config, colorspace),
        ).map(measured)

    def severity(self, bars: Iterable[Threshold]) -> Severity:
        """Returns worst grade across thresholds."""
        return max((bar.graded(self.measures) for bar in bars), default=Severity.PASS)


# --- [OPERATIONS] -----------------------------------------------------------------------


def perceptual_difference(
    reference: NDArray[numpy.float32], test: NDArray[numpy.float32], config: PyOpenColorIO.Config, colorspace: WorkingSpace | str, /, *, pixels_per_degree: float = 0.0
) -> Outcome[NDArray[numpy.float32]]:
    """Measures how visible the change from `reference` to `test` is in each pixel, by FLIP over equal RGB or associated RGBA planes.

    Scene-linear and HDR display colors compare over the exposures their peak spans. `pixels_per_degree`
    is the viewer's, OpenImageIO's own for a desktop display at zero.

    Returns:
        `(height, width, 1)` differences from 0 to 1, or shape, color space and processing faults.
    """

    def flipped(built: PyOpenColorIO.Processor, *, high_range: bool) -> Outcome[NDArray[numpy.float32]]:
        cpu = built.getDefaultCPUProcessor()
        first, second = (numpy.ascontiguousarray((plane if cpu.isNoOp() else applied(cpu, plane))[..., :3], dtype=numpy.float32) for plane in (reference, test))
        luminance = numpy.asarray(BT709_RGB_TO_XYZ[1], dtype=numpy.float32)
        peak = max(float(numpy.nanmax(plane @ luminance, initial=GRAY)) for plane in (first, second)) if high_range else GRAY
        buffers = OpenImageIO.ImageBuf(first), OpenImageIO.ImageBuf(second)
        return checked(OpenImageIO.ImageBufAlgo.FLIP_diff(*buffers, hdr=int(high_range), maxluminance=peak, medianluminance=GRAY, ppd=pixels_per_degree)).bind(pixels)

    def compared(space: PyOpenColorIO.ColorSpace) -> Outcome[NDArray[numpy.float32]]:
        high_range = space.getReferenceSpaceType() == PyOpenColorIO.REFERENCE_SPACE_SCENE or hdr(space)
        to_rec709 = xyz(config, space.getName()).map(lambda transform: PyOpenColorIO.GroupTransform([transform, matrix(BT709_XYZ_TO_RGB)]))
        return to_rec709.bind(partial(processor, config)).bind(partial(flipped, high_range=high_range))

    named = (
        color_space(config, colorspace)
        .map_error(lambda _: Fault.of(Reason.ABSENT, config.getName() or config, member=colorspace))
        .filter_with(lambda space: not space.isData(), lambda space: Fault.of(Reason.INVALID, space.getName(), member="RGB colorspace"))
    )
    return _paired(perceptual_difference, reference, test).bind(lambda _: named).bind(compared)


def box_ssim(reference: NDArray[numpy.float32], test: NDArray[numpy.float32], *, data_range: float, win_size: int) -> tuple[float, NDArray[numpy.float32]]:
    """Computes box-window SSIM with sample covariance, as `skimage.metrics.structural_similarity` does, over a plane or each of its channels.

    Rows measure in bands with the window's own margin around them, so memory stays near the size of the map.

    Returns:
        Mean over whole windows, and the map.
    """
    c1, c2 = (0.01 * data_range) ** 2, (0.03 * data_range) ** 2
    margin, sample = win_size // 2, win_size**2 / (win_size**2 - 1.0)
    size, height = (win_size, win_size, *(1,) * (reference.ndim - 2)), len(reference)
    ssim = numpy.empty(reference.shape, dtype=numpy.float32)
    sums = numpy.zeros(height)

    def measure(rows: "slice[int, int, None]") -> None:
        first, last = max(rows.start - 2 * margin, 0), min(rows.stop + 2 * margin, height)
        x, y = reference[first:last].astype(numpy.float64), test[first:last].astype(numpy.float64)
        mean_x, mean_y = uniform_filter(x, size), uniform_filter(y, size)
        square_x, square_y, product = mean_x * mean_x, mean_y * mean_y, mean_x * mean_y
        variance = sample * (uniform_filter(x * x, size) + uniform_filter(y * y, size) - square_x - square_y)
        covariance = sample * (uniform_filter(x * y, size) - product)
        held = (((2.0 * product + c1) * (2.0 * covariance + c2)) / ((square_x + square_y + c1) * (variance + c2)))[rows.start - first : rows.stop - first]
        ssim[rows], sums[rows] = held, held[:, margin : held.shape[1] - margin].reshape(len(held), -1).sum(axis=1)

    map_row_bands(measure, height, 8 * math.prod(reference.shape[1:]))
    whole = sums[margin : height - margin]
    return float(whole.sum() / (whole.size * math.prod(reference.shape[2:]) * (reference.shape[1] - 2 * margin))), ssim


def _paired(subject: object, reference: NDArray[numpy.float32], test: NDArray[numpy.float32], /) -> Outcome[None]:
    if test.shape == reference.shape and reference.ndim == 3 and reference.shape[2] in {3, 4} and reference.size:
        return Ok(None)
    return Error(Fault.of(Reason.OUTSIDE, subject, test.shape, member=f"nonempty RGB or RGBA planes of the reference shape {reference.shape}"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Comparison", "DifferencePlate", "Metric", "Severity", "Threshold", "box_ssim", "perceptual_difference"]
