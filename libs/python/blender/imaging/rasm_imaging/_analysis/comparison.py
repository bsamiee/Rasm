"""Signal, structural, and perceptual comparison of written image planes."""

from collections.abc import Iterable, Mapping
from enum import auto, IntEnum
from functools import partial
import math
from types import MappingProxyType
from typing import ClassVar

from colour.models import RGB_COLOURSPACE_BT709
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
import numpy as np
import numpy.typing as npt
import OpenImageIO
import PyOpenColorIO
from skimage.metrics import normalized_root_mse, structural_similarity

from rasm_imaging._color.processors import GRAY, hdr, matrix, processor, xyz
from rasm_imaging._files.buffers import applied, checked, pixels
from rasm_records import Fault, Frozen, NonNegative, Outcome, paired, Reason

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
        holds = self.metric.holds
        return (
            option
            .of_optional(measures.get(self.metric))
            .map(lambda value: Severity.REFUSE if not holds(value, self.refuse) else Severity.ADVISORY if not holds(value, self.advisory) else Severity.PASS)
            .default_value(Severity.UNMEASURED)
        )


class Comparison(Frozen, frozen=True, kw_only=True, eq=False):
    """Metric measures, difference planes, and SSIM map."""

    structural_window: ClassVar[int] = 7
    measures: Mapping[Metric, float]
    difference: npt.NDArray[np.float32]
    perceptual: npt.NDArray[np.float32]
    structural: Option[npt.NDArray[np.float64]]

    @classmethod
    def of(cls, reference: npt.NDArray[np.float32], test: npt.NDArray[np.float32], config: PyOpenColorIO.Config, colorspace: str, *, data_range: float) -> Outcome["Comparison"]:
        """Compares RGB codes of equal-shape planes with `data_range` for SSIM, and measures FLIP on the Rec.709 reference gamut."""
        if reference.shape != test.shape:
            return Error(Fault.of(Reason.OUTSIDE, cls, test.shape, member=f"test planes of the reference shape {reference.shape}"))
        first, second = OpenImageIO.ImageBuf(reference[..., :3]), OpenImageIO.ImageBuf(test[..., :3])

        @np.errstate(divide="ignore", invalid="ignore")
        def measured(parts: tuple[OpenImageIO.CompareResults, npt.NDArray[np.float32], npt.NDArray[np.float32]]) -> Comparison:
            signal, difference, flip = parts
            reference_color, test_color = reference[..., :3].astype(np.float64), test[..., :3].astype(np.float64)
            normalized = float(normalized_root_mse(reference_color, test_color, normalization="euclidean"))
            side = min(cls.structural_window, *reference.shape[:2])
            window = side - 1 + side % 2
            structural = Some(structural_similarity(reference_color, test_color, data_range=data_range, channel_axis=-1, win_size=window, full=True)) if window >= 3 else NOTHING
            measures = {
                Metric.MEAN_ERROR: signal.meanerror,
                Metric.RMS_ERROR: signal.rms_error,
                Metric.MAX_ERROR: signal.maxerror,
                Metric.PSNR: signal.PSNR,
                **({Metric.NRMSE: normalized} if math.isfinite(normalized) else {}),
                Metric.FLIP: float(flip.mean(dtype=np.float64)),
                **dict(structural.map(lambda answer: (Metric.SSIM, float(answer[0]))).to_list()),
            }
            return cls(measures=MappingProxyType(measures), difference=difference, perceptual=flip, structural=structural.map(lambda answer: answer[1]))

        def perceptual(space: PyOpenColorIO.ColorSpace) -> Outcome[npt.NDArray[np.float32]]:
            high_range = space.getReferenceSpaceType() == PyOpenColorIO.REFERENCE_SPACE_SCENE or hdr(space)
            transform = PyOpenColorIO.GroupTransform([xyz(config, space.getName()), matrix(np.asarray(RGB_COLOURSPACE_BT709.matrix_XYZ_to_RGB, dtype=np.float64))])
            return processor(config, transform).bind(partial(_flipped, reference, test, high_range=high_range))

        return paired(
            Ok(OpenImageIO.ImageBufAlgo.compare(first, second, math.inf, math.inf)).filter_with(
                lambda result: not result.error, lambda _: Fault.of(Reason.FAILED, f"comparison of {reference.shape} planes", OpenImageIO.geterror())
            ),
            checked(OpenImageIO.ImageBufAlgo.absdiff(first, second)).bind(pixels),
            option
            .of_optional(config.getColorSpace(colorspace))
            .to_result_with(lambda: Fault.of(Reason.ABSENT, config.getName() or config, member=colorspace))
            .filter_with(lambda space: not space.isData(), lambda space: Fault.of(Reason.INVALID, space.getName(), member="RGB colorspace"))
            .bind(perceptual),
        ).map(measured)

    def severity(self, bars: Iterable[Threshold]) -> Severity:
        """Returns worst grade across thresholds."""
        return max((bar.graded(self.measures) for bar in bars), default=Severity.PASS)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _flipped(reference: npt.NDArray[np.float32], test: npt.NDArray[np.float32], built: PyOpenColorIO.Processor, /, *, high_range: bool) -> Outcome[npt.NDArray[np.float32]]:
    """Measures both planes in linear Rec.709 with exposure limits from the observed HDR peak."""
    cpu = built.getDefaultCPUProcessor()

    def prepared(plane: npt.NDArray[np.float32]) -> npt.NDArray[np.float32]:
        if cpu.isNoOp():
            return plane[..., :3]
        if plane.shape[-1] == 4:
            return applied(cpu, plane)[..., :3]
        linear = plane.copy(order="C")
        cpu.applyRGB(linear)
        return linear

    first, second = prepared(reference), prepared(test)
    luminance = np.asarray(RGB_COLOURSPACE_BT709.matrix_RGB_to_XYZ[1], dtype=np.float32)
    peak = max(float(np.nanmax(plane @ luminance, initial=GRAY)) for plane in (first, second)) if high_range else GRAY
    return checked(OpenImageIO.ImageBufAlgo.FLIP_diff(OpenImageIO.ImageBuf(first), OpenImageIO.ImageBuf(second), hdr=int(high_range), maxluminance=peak, medianluminance=GRAY)).bind(pixels)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Comparison", "Metric", "Severity", "Threshold"]
