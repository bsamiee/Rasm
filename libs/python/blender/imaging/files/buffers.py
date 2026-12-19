"""OpenImageIO buffers: stored channel depths, integer codings, read-only array records, checked reads, fits, window-keeping resizes, and alpha association.

`unassociated` and `associated` round trip keeping color at zero alpha, and `premultiplied` associates straight color.
"""

from collections.abc import Callable
from enum import auto, Enum, IntEnum
from fractions import Fraction
import functools
import math
from typing import Literal, overload

from expression import Ok, option
from expression.collections import seq
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.records.faults import Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------

type Coded = numpy.uint8 | numpy.uint16 | numpy.float32
type IntegerDepth = Literal[Depth.UINT8, Depth.UINT16]


class Coding(Enum):
    """Integer coding of straight display values: nearest codes, Floyd-Steinberg diffusion of color errors in raster order, or O(1) triangular-PDF blue-noise dithering, each with alpha rounded."""

    ROUNDED = auto()
    DIFFUSED = auto()
    BLUE_NOISE = auto()

    def coded(self, plane: NDArray[numpy.float32], depth: IntegerDepth, /, *, alpha_channel: int | None = None, straight: bool = True) -> Outcome[NDArray[numpy.uint8 | numpy.uint16]]:
        """Returns contiguous integer codes of the same shape, with NaN treated as zero.

        Quantization scales samples to float32 code units and rounds ties to even.
        Diffusion adds incoming error before clamping color samples along anti-diagonal wavefronts.
        Blue-noise dithering adds a zero-mean triangular-PDF offset from OpenImageIO's blue-noise tile to strictly interior color samples, preserving exact endpoints.
        """
        integer = numpy.uint8 if depth is Depth.UINT8 else numpy.uint16
        levels = float(numpy.iinfo(integer).max)
        values = numpy.copy(plane, order="C") if straight else unassociated(plane, alpha_channel=alpha_channel)
        numpy.copyto(values, 0.0, where=numpy.isnan(values))

        def rounded(samples: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
            numpy.clip(samples, 0.0, 1.0, out=samples)
            samples *= levels
            return numpy.rint(samples, out=samples)

        match self:
            case Coding.ROUNDED:
                return Ok(rounded(values).astype(integer))
            case _:
                channels, _ = channel_indices(values.shape[-1], alpha_channel)
                selection = channel_selection(channels)
                color = values[..., selection]
                other = tuple(index for index in range(values.shape[-1]) if index not in channels)
                values[..., other] = rounded(values[..., other])

        match self:
            case Coding.BLUE_NOISE:
                tile = blue_noise_tpdf()
                rows, columns = numpy.ogrid[: color.shape[0], : color.shape[1]]
                dither = tile[rows % tile.shape[0], columns % tile.shape[1], : color.shape[-1]]
                interior = (color > 0.0) & (color < 1.0)
                numpy.clip(color, 0.0, 1.0, out=color)
                color *= levels
                numpy.add(color, dither, where=interior, out=color)
                numpy.clip(color, 0.0, levels, out=color)
                numpy.rint(color, out=color)
            case Coding.DIFFUSED:
                diffused(color, levels)

        if isinstance(selection, tuple):
            values[..., selection] = color
        return Ok(values.astype(integer))


def diffused(color: NDArray[numpy.float32], levels: float) -> None:
    height, width, channels = color.shape
    headroom = 0.5 / levels
    numpy.clip(color, -headroom, 1.0 + headroom, out=color)
    color *= levels
    ring = numpy.zeros((height + 1, 4, channels), numpy.float32)

    def wavefront(step: int) -> None:
        low, high = max(0, (step - width + 2) // 2), min(height - 1, step // 2)
        rows, ahead = numpy.arange(low, high + 1), min(high, (step - 1) // 2) + 1
        columns = step - 2 * rows
        visited = numpy.clip(color[rows, columns] + ring[low : high + 1, step % 4], 0.0, levels)
        rounded = numpy.rint(visited)
        color[rows, columns], error = rounded, visited - rounded
        ring[low : high + 1, step % 4] = 0.0
        ring[low + 1 : ahead + 1, (step + 1) % 4] += error[: ahead - low] * (3 / 16)
        ring[low + 1 : high + 2, (step + 2) % 4] += error * (5 / 16)
        ring[low + 1 : high + 2, (step + 3) % 4] += error * (1 / 16)
        ring[low : high + 1, (step + 1) % 4] += error * (7 / 16)

    seq.iter(wavefront)(range(width + 2 * height - 2))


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

    def coded(self, plane: NDArray[numpy.float32], coding: Coding = Coding.ROUNDED, *, alpha_channel: int | None = None, straight: bool = True) -> Outcome[NDArray[Coded]]:
        """Quantizes integer depths to straight codes, leaving floating-point planes in their supplied association."""
        match self:
            case Depth.UINT8 | Depth.UINT16 as integer:
                return coding.coded(plane, integer, alpha_channel=alpha_channel, straight=straight)
            case Depth.HALF | Depth.FLOAT:
                return Ok(plane)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DITHER]


@functools.cache
def native_blue_noise() -> NDArray[numpy.float32]:
    """Returns the uniform read-only float32 blue-noise tile supplied by OpenImageIO."""
    tile = numpy.asarray(OpenImageIO.ImageBufAlgo.bluenoise_image().get_pixels(OpenImageIO.FLOAT), dtype=numpy.float32)
    tile.setflags(write=False)
    return tile


@functools.cache
def blue_noise_tpdf() -> NDArray[numpy.float32]:
    """Returns the RGB triangular-PDF blue-noise tile on `[-1, 1]`."""
    centered = 2.0 * native_blue_noise()[..., :3] - 1.0
    tile = numpy.asarray(numpy.copysign(1.0 - numpy.sqrt(1.0 - numpy.abs(centered)), centered), dtype=numpy.float32)
    tile.setflags(write=False)
    return tile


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


def channel_indices(count: int, alpha_channel: int | None) -> tuple[tuple[int, ...], int]:
    alpha = (3 if count >= 4 else -1) if alpha_channel is None else alpha_channel
    return tuple(index for index in range(min(count, 4)) if index != alpha)[:3], alpha


def fill_rgb(target: NDArray[numpy.float32], values: NDArray[numpy.float32], channels: tuple[int, ...], /) -> None:
    match channels:
        case (gray,):
            target[...] = values[..., gray : gray + 1]
        case (0, 1, 2):
            target[...] = values[..., :3]
        case _:
            target[..., : len(channels)] = values[..., channels]
            target[..., len(channels) :] = 0.0


def rgba(values: NDArray[numpy.float32], *, alpha_channel: int | None = None) -> NDArray[numpy.float32]:
    """Returns associated RGBA, replicating gray and using zero for omitted RGB components."""
    colors, alpha = channel_indices(values.shape[-1], alpha_channel)
    match colors, alpha, values.shape[-1]:
        case (0, 1, 2), 3, 4:
            return values
        case _:
            out = numpy.empty((*values.shape[:-1], 4), dtype=numpy.float32)
            fill_rgb(out[..., :3], values, colors)
            out[..., 3] = values[..., alpha] if alpha >= 0 else 1.0
            return out


# --- [ASSOCIATION]


def channel_selection(channels: tuple[int, ...]) -> "slice[None, int, None] | tuple[int, ...]":
    return slice(len(channels)) if channels == tuple(range(len(channels))) else channels


def scaled_color(values: NDArray[numpy.float32], alpha_channel: int | None, *, divide: bool = False, positive: bool) -> NDArray[numpy.float32]:
    out = numpy.array(values, dtype=numpy.float32, copy=True, order="C")
    colors, alpha = channel_indices(out.shape[-1], alpha_channel)
    if alpha >= 0:
        scale = out[..., alpha : alpha + 1]
        selection = channel_selection(colors)
        color = out[..., selection]
        operation = numpy.divide if divide else numpy.multiply
        operation(color, scale, out=color, where=scale > 0.0 if positive else True)
        if isinstance(selection, tuple):
            out[..., selection] = color
    return out


def unassociated(values: NDArray[numpy.float32], *, alpha_channel: int | None = None) -> NDArray[numpy.float32]:
    """Divides color by positive alpha, preserving color at zero alpha."""
    return scaled_color(values, alpha_channel, divide=True, positive=True)


def associated(values: NDArray[numpy.float32], *, alpha_channel: int | None = None) -> NDArray[numpy.float32]:
    """Multiplies color by positive alpha, preserving color at zero alpha."""
    return scaled_color(values, alpha_channel, positive=True)


def premultiplied(values: NDArray[numpy.float32], *, alpha_channel: int | None = None) -> NDArray[numpy.float32]:
    """Multiplies straight color by alpha, zeroing color at zero alpha."""
    return scaled_color(values, alpha_channel, positive=False)


def applied(
    operation: PyOpenColorIO.CPUProcessor | Callable[[NDArray[numpy.float32]], NDArray[numpy.float32]], values: NDArray[numpy.float32], *, straight: bool = False, alpha_channel: int | None = None
) -> NDArray[numpy.float32]:
    """Transforms color without changing channel layout, auxiliary channels or alpha.

    Gray supplies neutral RGB, and red plus green supplies zero blue. Explicit alpha overrides
    inference from RGBA layout. Associated color at zero alpha retains its additive contribution.

    Returns:
        The transformed plane in the original channel layout.
    """
    out = numpy.array(values, dtype=numpy.float32, copy=True, order="C")
    colors, alpha = channel_indices(out.shape[-1], alpha_channel)
    if not out.size or not colors or (isinstance(operation, PyOpenColorIO.CPUProcessor) and operation.isNoOp()):
        return out
    match operation:
        case PyOpenColorIO.CPUProcessor() if alpha < 0:
            packed = out if out.shape[-1] == 3 else numpy.empty((*out.shape[:-1], 3), numpy.float32)
            if packed is not out:
                fill_rgb(packed, out, colors)
        case PyOpenColorIO.CPUProcessor():
            packed = rgba(out, alpha_channel=alpha)
        case transform if alpha < 0 and out.shape[-1] <= 3:
            return numpy.ascontiguousarray(transform(out), dtype=numpy.float32)
        case _:
            packed = rgba(out, alpha_channel=alpha)

    color = packed[..., :3] if packed.shape[-1] == 4 else packed
    coverage = values[..., alpha : alpha + 1]
    positive = coverage > 0.0 if alpha >= 0 and not straight else None
    if positive is not None:
        numpy.divide(color, coverage, out=color, where=positive)
    match operation:
        case PyOpenColorIO.CPUProcessor() if alpha < 0:
            operation.applyRGB(packed)
        case PyOpenColorIO.CPUProcessor():
            operation.applyRGBA(packed)
            packed[..., 3:4] = coverage
        case transform:
            color[...] = transform(color)
    if positive is not None:
        numpy.multiply(color, coverage, out=color, where=positive)
    if packed is not out:
        out[..., colors] = color[..., : len(colors)]
    return out


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Coded",
    "Coding",
    "Depth",
    "IntegerDepth",
    "applied",
    "associated",
    "blue_noise_tpdf",
    "checked",
    "fitted",
    "located",
    "native_blue_noise",
    "pixels",
    "premultiplied",
    "rescaled",
    "resized",
    "rgba",
    "unassociated",
]
