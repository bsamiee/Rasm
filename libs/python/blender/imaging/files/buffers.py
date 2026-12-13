"""OpenImageIO buffers: stored channel depths, integer codings, checked reads, fits, window-keeping resizes, and alpha association.

`unassociated` and `associated` round trip keeping color at zero alpha, and `premultiplied` associates straight color.
"""

from collections.abc import Callable
from enum import auto, Enum, IntEnum
from fractions import Fraction
import functools
import math
from typing import Final, Literal, overload

from expression import Ok, option
from expression.collections import seq
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.records import Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------

type Coded = numpy.uint8 | numpy.uint16 | numpy.float32
type IntegerDepth = Literal[Depth.UINT8, Depth.UINT16]


class Coding(Enum):
    """Integer coding of straight display values: nearest codes, or Floyd-Steinberg diffusion of separate color errors in raster order with alpha rounded."""

    ROUNDED = auto()
    DIFFUSED = auto()

    def coded(self, plane: NDArray[numpy.float32], depth: IntegerDepth, /) -> Outcome[NDArray[numpy.uint8 | numpy.uint16]]:
        """Returns contiguous integer codes of the same shape, with NaN treated as zero.

        Quantization scales samples to float32 code units and rounds ties to even.
        Diffusion adds incoming error before clamping color samples along anti-diagonal wavefronts.
        Incoming weights sum to at most one, so a half-code margin keeps saturated samples saturated.
        """
        integer = numpy.uint8 if depth is Depth.UINT8 else numpy.uint16
        levels = float(numpy.iinfo(integer).max)
        values = numpy.copy(plane, order="C")
        numpy.copyto(values, 0.0, where=numpy.isnan(values))
        rounded = values if self is Coding.ROUNDED else values[..., 3:]
        numpy.clip(rounded, 0.0, 1.0, out=rounded)
        rounded *= levels
        numpy.rint(rounded, out=rounded)
        match self:
            case Coding.ROUNDED:
                return Ok(values.astype(integer))
            case Coding.DIFFUSED:
                height, width, _ = plane.shape
                color = values[..., :3]
                headroom = 0.5 / levels
                numpy.clip(color, -headroom, 1.0 + headroom, out=color)
                color *= levels
                ring = numpy.zeros((height + 1, 4, color.shape[2]), numpy.float32)

                def wavefront(step: int) -> None:
                    low, high = max(0, (step - width + 2) // 2), min(height - 1, step // 2)
                    rows, ahead = numpy.arange(low, high + 1), min(high, (step - 1) // 2) + 1
                    columns = step - 2 * rows
                    visited = numpy.clip(color[rows, columns] + ring[low : high + 1, step % 4], 0.0, levels)
                    rounded_step = numpy.rint(visited)
                    color[rows, columns], error = rounded_step, visited - rounded_step
                    ring[low : high + 1, step % 4] = 0.0
                    ring[low + 1 : ahead + 1, (step + 1) % 4] += error[: ahead - low] * (3 / 16)
                    ring[low + 1 : high + 2, (step + 2) % 4] += error * (5 / 16)
                    ring[low + 1 : high + 2, (step + 3) % 4] += error * (1 / 16)
                    ring[low : high + 1, (step + 1) % 4] += error * (7 / 16)

                seq.iter(wavefront)(range(width + 2 * height - 2))
                return Ok(values.astype(integer))


class Depth(IntEnum):
    """Stored channel type, its value the OpenImageIO base type."""

    UINT8 = OpenImageIO.UINT8.value
    UINT16 = OpenImageIO.UINT16.value
    HALF = OpenImageIO.HALF.value
    FLOAT = OpenImageIO.FLOAT.value

    @property
    def basetype(self) -> OpenImageIO.BASETYPE:
        """OpenImageIO base type of the depth."""
        return OpenImageIO.BASETYPE(self)

    @property
    def bits(self) -> int:
        """Bits each stored channel holds."""
        return OpenImageIO.TypeDesc(self.basetype).size() * 8

    def coded(self, plane: NDArray[numpy.float32], coding: Coding = Coding.ROUNDED) -> Outcome[NDArray[Coded]]:
        """Returns straight display values stored at the depth, with integer depths quantized through `coding`."""
        match self:
            case Depth.UINT8 | Depth.UINT16 as integer:
                return coding.coded(plane, integer)
            case Depth.HALF | Depth.FLOAT:
                return Ok(plane)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CHECKS]


def checked(image: OpenImageIO.ImageBuf) -> Outcome[OpenImageIO.ImageBuf]:
    """Returns buffer, or `FAILED` fault when buffer holds an error."""
    return Ok(image).filter_with(lambda held: not held.has_error, lambda held: Fault.of(Reason.FAILED, held.name, held.geterror()))


def located(values: NDArray[numpy.float32 | numpy.uint8], like: OpenImageIO.ImageBuf) -> Outcome[OpenImageIO.ImageBuf]:
    """Returns values as buffer with metadata, origin, and full window of `like`."""
    image = OpenImageIO.ImageBuf(values)
    image.copy_metadata(like)
    image.set_origin(like.xbegin, like.ybegin, like.zbegin)
    image.roi_full = like.roi_full
    return checked(image)


@overload
def pixels(image: OpenImageIO.ImageBuf) -> Outcome[NDArray[numpy.float32]]: ...
@overload
def pixels(image: OpenImageIO.ImageBuf, depth: Literal[Depth.UINT8]) -> Outcome[NDArray[numpy.uint8]]: ...
@overload
def pixels(image: OpenImageIO.ImageBuf, depth: IntegerDepth) -> Outcome[NDArray[numpy.uint8 | numpy.uint16]]: ...
def pixels(image: OpenImageIO.ImageBuf, depth: Depth = Depth.FLOAT) -> Outcome[NDArray[Coded | numpy.float16]]:
    """Returns pixels of buffer stored at `depth`, float32 by default, or `FAILED` fault."""
    return option.of_optional(image.get_pixels(depth.basetype)).to_result_with(lambda: Fault.of(Reason.FAILED, image.name, image.geterror()))


# --- [FITS]


def fitted(values: NDArray[numpy.float32], size: tuple[int, int], /, *, filtername: str = "", exact: bool = False) -> Outcome[NDArray[numpy.float32]]:
    """Returns linear-light values shrunk through `filtername` to fit inside `size` width and height at their aspect, unchanged within it, or with `exact` resized to `size` at their fractional fit and letterboxed."""
    width, height = size
    return (
        checked(OpenImageIO.ImageBufAlgo.fit(OpenImageIO.ImageBuf(values), filtername=filtername, exact=exact, roi=OpenImageIO.ROI(0, width, 0, height))).bind(pixels)
        if values.shape[1] > width or values.shape[0] > height or (exact and values.shape[:2] != (height, width))
        else Ok(values)
    )


def rescaled(spec: OpenImageIO.ImageSpec, width: int, /) -> OpenImageIO.ImageSpec:
    """Returns a copy of `spec` with its display window at `width` and its aspect, the data window scaled with it and grown outward to whole pixels."""
    height = max(1, round(Fraction(spec.full_height * width, spec.full_width)))
    across, down = Fraction(width, spec.full_width), Fraction(height, spec.full_height)
    left, upper = math.floor((spec.x - spec.full_x) * across), math.floor((spec.y - spec.full_y) * down)
    right, lower = math.ceil((spec.x + spec.width - spec.full_x) * across), math.ceil((spec.y + spec.height - spec.full_y) * down)
    scaled = OpenImageIO.ImageSpec(spec)
    scaled.x, scaled.y, scaled.width, scaled.height = left, upper, right - left, lower - upper
    scaled.full_x, scaled.full_y, scaled.full_width, scaled.full_height = 0, 0, width, height
    return scaled


def resized(image: OpenImageIO.ImageBuf, spec: OpenImageIO.ImageSpec, /, *, filtername: str = "") -> Outcome[OpenImageIO.ImageBuf]:
    """Returns the buffer resampled through `filtername` into the data and display windows of `spec`, display window onto display window, or `FAILED` fault."""
    target = OpenImageIO.ImageBuf(spec)
    OpenImageIO.ImageBufAlgo.resize(target, image, filtername=filtername, roi=target.roi)
    return checked(target)


# --- [CHANNELS]


def rgba(values: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
    """Returns associated gray or RGB as RGBA with opaque alpha, existing RGBA unchanged."""
    return values if values.shape[-1] == 4 else numpy.pad(numpy.broadcast_to(values, (*values.shape[:-1], 3)), ((0, 0),) * (values.ndim - 1) + ((0, 1),), constant_values=1.0)


# --- [ASSOCIATION]


def _alpha(operation: Callable[[OpenImageIO.ImageBuf], OpenImageIO.ImageBuf], values: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
    """Returns contiguous float32 copy of color rows or planes through an alpha operation, unchanged without alpha."""
    return numpy.asarray(operation(OpenImageIO.ImageBuf(numpy.ascontiguousarray(values).reshape(1, -1, values.shape[-1]))).get_pixels(OpenImageIO.FLOAT), dtype=numpy.float32).reshape(values.shape)


unassociated: Final = functools.partial(_alpha, OpenImageIO.ImageBufAlgo.unpremult)
associated: Final = functools.partial(_alpha, OpenImageIO.ImageBufAlgo.repremult)
premultiplied: Final = functools.partial(_alpha, OpenImageIO.ImageBufAlgo.premult)


def applied(operation: PyOpenColorIO.CPUProcessor | Callable[[NDArray[numpy.float32]], NDArray[numpy.float32]], values: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
    """Applies OCIO processor or straight-RGB operation to the RGB of associated colors, alpha passing through unchanged."""
    straight = unassociated(values)
    color = numpy.ascontiguousarray(straight[..., :3])
    match operation:
        case PyOpenColorIO.CPUProcessor():
            operation.applyRGB(color)
            straight[..., :3] = color
        case _:
            straight[..., :3] = operation(color)
    return associated(straight)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Coded", "Coding", "Depth", "IntegerDepth", "applied", "associated", "checked", "fitted", "located", "pixels", "premultiplied", "rescaled", "resized", "rgba", "unassociated"]
