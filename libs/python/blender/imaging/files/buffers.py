"""OpenImageIO buffers: stored channel depths, integer codings, read-only array records, checked reads, fits, window-keeping resizes, and alpha association.

`unassociated` and `associated` round trip keeping color at zero alpha, and `premultiplied` associates straight color.
"""

from collections.abc import Callable
from enum import auto, Enum, IntEnum
from fractions import Fraction
import functools
import math
from typing import Literal, overload

from expression import Ok, option, Some
from expression.collections import seq
import msgspec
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

    def coded(self, plane: NDArray[numpy.float32], depth: IntegerDepth, /, *, alpha_channel: int | None = None) -> Outcome[NDArray[numpy.uint8 | numpy.uint16]]:
        """Returns contiguous integer codes of the same shape, with NaN treated as zero.

        Quantization scales samples to float32 code units and rounds ties to even.
        Diffusion adds incoming error before clamping color samples along anti-diagonal wavefronts.
        Blue-noise dithering adds a zero-mean triangular-PDF offset from OpenImageIO's blue-noise tile to strictly interior color samples, preserving exact endpoints.
        """
        integer = numpy.uint8 if depth is Depth.UINT8 else numpy.uint16
        levels = float(numpy.iinfo(integer).max)
        values = numpy.copy(plane, order="C")
        numpy.copyto(values, 0.0, where=numpy.isnan(values))
        count = values.shape[-1]
        color_channels, _ = channel_indices(count, alpha_channel)
        leading = color_channels == tuple(range(len(color_channels)))
        color_slice = slice(len(color_channels)) if leading else color_channels
        rounded_channels = slice(len(color_channels), None) if leading else tuple(index for index in range(count) if index not in color_channels)
        rounded = values if self is Coding.ROUNDED else values[..., rounded_channels]
        numpy.clip(rounded, 0.0, 1.0, out=rounded)
        rounded *= levels
        numpy.rint(rounded, out=rounded)
        if self is not Coding.ROUNDED and not leading:
            values[..., rounded_channels] = rounded
        match self:
            case Coding.ROUNDED:
                return Ok(values.astype(integer))
            case Coding.BLUE_NOISE:
                height, width, _ = plane.shape
                color = values[..., color_slice]
                numpy.clip(color, 0.0, 1.0, out=color)
                interior = (color > 0.0) & (color < 1.0)
                color *= levels
                tile = blue_noise_tpdf()
                dither = tile[numpy.arange(height) % tile.shape[0]][:, numpy.arange(width) % tile.shape[1], : color.shape[2]]
                color += numpy.where(interior, dither, numpy.float32(0.0))
                numpy.clip(color, 0.0, levels, out=color)
                numpy.rint(color, out=color)
                if not leading:
                    values[..., color_slice] = color
                return Ok(values.astype(integer))
            case Coding.DIFFUSED:
                height, width, _ = plane.shape
                color = values[..., color_slice]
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
                if not leading:
                    values[..., color_slice] = color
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

    def coded(self, plane: NDArray[numpy.float32], coding: Coding = Coding.ROUNDED, *, alpha_channel: int | None = None) -> Outcome[NDArray[Coded]]:
        """Returns straight display values stored at the depth, with integer depths quantized through `coding`."""
        match self:
            case Depth.UINT8 | Depth.UINT16 as integer:
                return coding.coded(plane, integer, alpha_channel=alpha_channel)
            case Depth.HALF | Depth.FLOAT:
                return Ok(plane)


# --- [MODELS] ---------------------------------------------------------------------------


class Frozen(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Record whose array fields, held directly or in an option, are read-only from construction."""

    def __post_init__(self) -> None:
        """Marks every array field read-only."""
        seq.iter(lambda array: array.setflags(write=False))(
            array for name in self.__struct_fields__ for value in (getattr(self, name),) if isinstance(array := value.some if isinstance(value, Some) else value, numpy.ndarray)
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [DITHER]


@functools.lru_cache(maxsize=1)
def blue_noise_tpdf() -> NDArray[numpy.float32]:
    """Returns a cached read-only `(256, 256, 3)` triangular-PDF blue-noise tile on `[-1, 1]` from OpenImageIO."""
    raw = numpy.asarray(OpenImageIO.ImageBufAlgo.bluenoise_image().get_pixels(OpenImageIO.FLOAT), dtype=numpy.float32)[..., :3]
    centered = 2.0 * raw - 1.0
    tile = numpy.asarray(numpy.copysign(1.0 - numpy.sqrt(numpy.maximum(numpy.float32(0.0), 1.0 - numpy.abs(centered))), centered), dtype=numpy.float32)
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


def unassociated(values: NDArray[numpy.float32], *, alpha_channel: int | None = None) -> NDArray[numpy.float32]:
    """Returns a contiguous float32 copy with RGB divided by positive alpha, preserving color at zero alpha and leaving non-alpha arrays unchanged."""
    out = numpy.array(values, dtype=numpy.float32, copy=True, order="C")
    colors, alpha = channel_indices(out.shape[-1], alpha_channel)
    if alpha >= 0:
        scale = out[..., alpha : alpha + 1]
        leading = alpha >= len(colors)
        color = out[..., : len(colors)] if leading else out[..., colors]
        numpy.divide(color, scale, out=color, where=scale > 0.0)
        if not leading:
            out[..., colors] = color
    return out


def associated(values: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
    """Returns a contiguous float32 copy with RGB multiplied by positive alpha, preserving color at zero alpha and leaving non-alpha arrays unchanged."""
    out = numpy.array(values, dtype=numpy.float32, copy=True, order="C")
    if out.shape[-1] >= 4:
        alpha = out[..., 3:4]
        numpy.multiply(out[..., :3], alpha, out=out[..., :3], where=alpha > 0.0)
    return out


def premultiplied(values: NDArray[numpy.float32], *, alpha_channel: int | None = None) -> NDArray[numpy.float32]:
    """Returns a contiguous float32 copy with RGB multiplied by alpha, zeroing color at zero alpha and leaving non-alpha arrays unchanged."""
    out = numpy.array(values, dtype=numpy.float32, copy=True, order="C")
    colors, alpha = channel_indices(out.shape[-1], alpha_channel)
    if alpha >= 0:
        scale = out[..., alpha : alpha + 1]
        leading = alpha >= len(colors)
        color = out[..., : len(colors)] if leading else out[..., colors]
        numpy.multiply(color, scale, out=color)
        if not leading:
            out[..., colors] = color
    return out


def applied(
    operation: PyOpenColorIO.CPUProcessor | Callable[[NDArray[numpy.float32]], NDArray[numpy.float32]], values: NDArray[numpy.float32], *, straight: bool = False, alpha_channel: int | None = None
) -> NDArray[numpy.float32]:
    """Transforms color samples, preserving zero-alpha additive RGB and bit-exact RGBA alpha.

    A single color channel denotes neutral gray. Two color channels denote red and green with zero blue.
    Specify the native alpha index for gray plus alpha or reordered channels. An explicit -1 means no alpha.

    Returns:
        Color-transformed values with the original channel count.
    """
    out = numpy.array(values, dtype=numpy.float32, copy=True, order="C")
    colors, alpha = channel_indices(out.shape[-1], alpha_channel)
    match operation, colors, alpha:
        case _, _, _ if out.size == 0 or not colors:
            return out
        case PyOpenColorIO.CPUProcessor(), (0, 1, 2), -1 if out.shape[-1] == 3:
            operation.applyRGB(out)
            return out
        case PyOpenColorIO.CPUProcessor(), _, -1:
            rgb = numpy.empty((*out.shape[:-1], 3), numpy.float32)
            fill_rgb(rgb, out, colors)
            operation.applyRGB(rgb)
            out[..., colors] = rgb[..., : len(colors)]
            return out
        case transform, _, -1 if not isinstance(transform, PyOpenColorIO.CPUProcessor) and out.shape[-1] <= 3:
            return numpy.ascontiguousarray(transform(out), dtype=numpy.float32)
        case _:
            pass
    packed = out if colors == (0, 1, 2) and alpha == 3 and out.shape[-1] == 4 else rgba(out, alpha_channel=alpha)
    color = packed[..., :3]
    coverage = values[..., alpha : alpha + 1] if alpha >= 0 else None
    scale = None if straight else coverage
    if scale is not None:
        positive = scale > 0.0
        numpy.divide(color, scale, out=color, where=positive)
    match operation:
        case PyOpenColorIO.CPUProcessor():
            operation.applyRGBA(packed)
            packed[..., 3:4] = values[..., alpha : alpha + 1]
        case transform:
            color[...] = transform(color)
    if scale is not None:
        numpy.multiply(color, scale, out=color, where=scale > 0.0)
    if packed is not out:
        out[..., colors] = color[..., : len(colors)]
    return out


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Coded",
    "Coding",
    "Depth",
    "Frozen",
    "IntegerDepth",
    "applied",
    "associated",
    "blue_noise_tpdf",
    "checked",
    "fitted",
    "located",
    "pixels",
    "premultiplied",
    "rescaled",
    "resized",
    "rgba",
    "unassociated",
]
