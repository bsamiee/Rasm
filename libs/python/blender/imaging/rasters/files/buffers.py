"""Pixels in memory: stored depths and their codes, OpenImageIO buffers, resampling, channel layouts, alpha association and color transforms.

`unassociated` and `associated` round trip keeping color at zero alpha, and `premultiplied` associates straight color.
"""

from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from contextvars import copy_context
from enum import auto, Enum, IntEnum
from fractions import Fraction
import functools
import math
from types import EllipsisType
from typing import Literal, overload

from expression import Error, Ok, option
from expression.collections import seq
import imagecodecs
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
    """Quantize straight display colors with rounding, error diffusion or blue noise. Alpha always rounds to the nearest code."""

    ROUNDED = auto()
    DIFFUSED = auto()
    BLUE_NOISE = auto()

    @overload
    def coded(self, plane: NDArray[numpy.float32], depth: "Literal[Depth.UINT8]", /, *, alpha_channel: int | None = None, straight: bool = True) -> NDArray[numpy.uint8]: ...
    @overload
    def coded(self, plane: NDArray[numpy.float32], depth: IntegerDepth, /, *, alpha_channel: int | None = None, straight: bool = True) -> NDArray[numpy.uint8 | numpy.uint16]: ...
    def coded(self, plane: NDArray[numpy.float32], depth: IntegerDepth, /, *, alpha_channel: int | None = None, straight: bool = True) -> NDArray[numpy.uint8 | numpy.uint16]:
        """Returns contiguous integer codes of the same shape, with NaN treated as zero.

        Quantization scales samples to float32 code units and rounds ties to even.
        Diffusion adds incoming error before clamping color samples along anti-diagonal wavefronts.
        Blue-noise dithering adds a zero-mean triangular-PDF offset from OpenImageIO's blue-noise tile to strictly interior color samples, preserving exact endpoints.
        """
        integer = numpy.uint8 if depth is Depth.UINT8 else numpy.uint16
        levels = float(numpy.iinfo(integer).max)
        channels, _ = channel_indices(plane.shape[-1], alpha_channel)
        selection, others = channel_selection(channels), tuple(index for index in range(plane.shape[-1]) if index not in channels)
        codes = numpy.empty(plane.shape, integer)

        def scaled(rows: "slice[int, int, None]") -> NDArray[numpy.float32]:
            values = numpy.array(plane[rows], dtype=numpy.float32, order="C") if straight else unassociated(plane[rows], alpha_channel=alpha_channel)
            numpy.copyto(values, 0.0, where=numpy.isnan(values))
            return values

        def rounded(values: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
            numpy.clip(values, 0.0, 1.0, out=values)
            values *= levels
            return numpy.rint(values, out=values)

        def store_rounded(rows: "slice[int, int, None]") -> None:
            codes[rows] = rounded(scaled(rows))

        def store_dithered(rows: "slice[int, int, None]") -> None:
            values, tile = scaled(rows), blue_noise_tpdf()
            color = values[..., selection]
            down, across = numpy.ogrid[rows, : color.shape[1]]
            offsets = numpy.where((color > 0.0) & (color < 1.0), tile[down % tile.shape[0], across % tile.shape[1], : len(channels)], 0.0)
            codes[rows][..., selection] = numpy.rint(numpy.clip(numpy.clip(color, 0.0, 1.0) * levels + offsets, 0.0, levels))
            codes[rows][..., others] = rounded(values[..., others])

        match self:
            case Coding.ROUNDED:
                map_row_bands(store_rounded, plane.shape[0], math.prod(plane.shape[1:]))
            case Coding.BLUE_NOISE:
                map_row_bands(store_dithered, plane.shape[0], math.prod(plane.shape[1:]))
            case Coding.DIFFUSED:
                values = scaled(numpy.s_[0 : plane.shape[0]])
                color = values[..., selection]
                diffused(color, levels)
                codes[..., selection], codes[..., others] = color, rounded(values[..., others])
        return codes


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

    def coded(self, plane: NDArray[numpy.float32], coding: Coding = Coding.ROUNDED, *, alpha_channel: int | None = None, straight: bool = True) -> NDArray[Coded]:
        """Quantizes integer depths to straight codes, leaving floating-point planes in their supplied association."""
        match self:
            case Depth.UINT8 | Depth.UINT16 as integer:
                return coding.coded(plane, integer, alpha_channel=alpha_channel, straight=straight)
            case Depth.HALF | Depth.FLOAT:
                return plane


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [THREADS]


def map_row_bands[T](work: Callable[["slice[int, int, None]"], T], rows: int, width: int, /) -> tuple[T, ...]:
    """Calls `work` with consecutive row slices.

    `width` estimates the samples per row. Multiple bands can run concurrently. A single band runs on the calling thread, including one empty slice for zero rows.

    Returns:
        One result per band in row order.
    """
    held = max(1, 2**19 // max(width, 1))
    match tuple(numpy.s_[start : min(start + held, rows)] for start in range(0, max(rows, 1), held)):
        case (whole,):
            return (work(whole),)
        case bands:
            with ThreadPoolExecutor(OpenImageIO.get_int_attribute("threads") or None) as pool:
                return tuple(ran.result() for ran in tuple(pool.submit(copy_context().run, work, band) for band in bands))


# --- [DITHER]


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


# --- [ACCESS]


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


def reduced[P: (numpy.uint8, numpy.uint16, numpy.float32)](plane: NDArray[P], region: tuple[float, float, float, float], size: tuple[int, int], /) -> Outcome[NDArray[P]]:
    """Averages the part of `region` under each pixel of `size`, its columns and rows, with every source pixel weighted by the area it shares.

    `region` is left, top, width and height in pixels from the top left. Integer codes are opaque
    display colors, averaged as light under the sRGB curve. A float plane is averaged as it stands.

    Returns:
        Reduced plane, the same samples for whole pixels at their own size, or `OUTSIDE` fault for a region past the plane or a size above the region's.
    """
    (left, top, width, height), (columns, rows) = region, size
    slack = 1e-6
    if min(left, top) < 0.0 or left + width > plane.shape[1] + slack or top + height > plane.shape[0] + slack:
        return Error(Fault.of(Reason.OUTSIDE, reduced, region, member=f"a region of the {plane.shape[1]} by {plane.shape[0]} plane"))
    if not (1 <= columns <= math.ceil(width) and 1 <= rows <= math.ceil(height)):
        return Error(Fault.of(Reason.OUTSIDE, reduced, size, member=f"at most the {width:g} by {height:g} pixels of its region"))
    if (width, height) == size and float(left).is_integer() and float(top).is_integer():
        return Ok(plane[int(top) : int(top) + rows, int(left) : int(left) + columns].copy())
    out = numpy.empty((rows, columns, plane.shape[2]), plane.dtype)
    across = numpy.minimum(left + width * numpy.arange(columns + 1) / columns, plane.shape[1])
    down = numpy.minimum(top + height * numpy.arange(rows + 1) / rows, plane.shape[0])
    first, last = math.floor(across[0]), math.ceil(across[-1])

    def average(band: "slice[int, int, None]") -> None:
        edges = down[band.start : band.stop + 1]
        upper = math.floor(edges[0])
        held = plane[upper : math.ceil(edges[-1]), first:last]
        match held.dtype:
            case numpy.dtype(type=numpy.float32):
                out[band] = _area_means(_area_means(held, edges - upper, 0), across - first, 1)
            case integer:
                levels = numpy.iinfo(integer.name).max
                light = applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_FORWARD), numpy.divide(held, levels, dtype=numpy.float32), alpha_channel=-1)
                means = _area_means(_area_means(light, edges - upper, 0), across - first, 1).astype(numpy.float32)
                out[band] = numpy.rint(applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_INVERSE), means, alpha_channel=-1).clip(0.0, 1.0) * levels)

    map_row_bands(average, rows, math.ceil(width * height * plane.shape[2] / rows))
    return Ok(out)


def _area_means(plane: NDArray[Coded | numpy.float64], edges: NDArray[numpy.float64], axis: int, /) -> NDArray[numpy.float64]:
    """Averages between consecutive fractional positions along an axis, each the difference of the running sum there."""
    total = numpy.cumulative_sum(plane, axis=axis, dtype=numpy.float64, include_initial=True)
    below = numpy.minimum(numpy.floor(edges).astype(numpy.intp), plane.shape[axis] - 1)
    lower, upper = numpy.take(total, below, axis), numpy.take(total, below + 1, axis)
    trailing = (1,) * (plane.ndim - 1 - axis)
    return numpy.asarray(numpy.diff(lower + (upper - lower) * (edges - below).reshape(-1, *trailing), axis=axis) / numpy.diff(edges).reshape(-1, *trailing), dtype=numpy.float64)


@functools.cache
def srgb_curve(direction: PyOpenColorIO.TransformDirection, /) -> PyOpenColorIO.CPUProcessor:
    """IEC 61966-2-1 transfer curve, forward from display values to light."""
    curve = PyOpenColorIO.ExponentWithLinearTransform(gamma=[2.4, 2.4, 2.4, 1.0], offset=[0.055, 0.055, 0.055, 0.0], direction=direction)
    return PyOpenColorIO.Config.CreateRaw().getProcessor(curve).getOptimizedCPUProcessor(PyOpenColorIO.OPTIMIZATION_LOSSLESS)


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


def channel_selection(channels: tuple[int, ...]) -> "slice[int, int, None] | tuple[int, ...]":
    """Index of some channels, a slice that shares their memory where they lie side by side."""
    first, last = (channels[0], channels[0] + len(channels)) if channels else (0, 0)
    return slice(first, last) if channels == tuple(range(first, last)) else channels


def _weighted(operation: numpy.ufunc, values: NDArray[numpy.float32], alpha_channel: int | None, *, hidden: bool) -> NDArray[numpy.float32]:
    """Combines color with its alpha, `hidden` keeping the color stored where alpha is zero."""
    colors, alpha = channel_indices(values.shape[-1], alpha_channel)
    selection = channel_selection(colors)
    out = numpy.empty(values.shape, dtype=numpy.float32)

    def weigh(rows: "slice[int, int, None]") -> None:
        held = out[rows]
        held[...] = values[rows]
        if alpha >= 0:
            coverage, color = held[..., alpha : alpha + 1], held[..., selection]
            held[..., selection] = operation(color, coverage, out=color, where=coverage > 0.0 if hidden else True)

    map_row_bands(weigh, values.shape[0], math.prod(values.shape[1:]))
    return out


def unassociated(values: NDArray[numpy.float32], *, alpha_channel: int | None = None) -> NDArray[numpy.float32]:
    """Divides color by positive alpha, preserving color at zero alpha."""
    return _weighted(numpy.divide, values, alpha_channel, hidden=True)


def associated(values: NDArray[numpy.float32], *, alpha_channel: int | None = None) -> NDArray[numpy.float32]:
    """Multiplies color by positive alpha, preserving color at zero alpha."""
    return _weighted(numpy.multiply, values, alpha_channel, hidden=True)


def premultiplied(values: NDArray[numpy.float32], *, alpha_channel: int | None = None) -> NDArray[numpy.float32]:
    """Multiplies straight color by alpha, zeroing color at zero alpha."""
    return _weighted(numpy.multiply, values, alpha_channel, hidden=False)


def applied(
    operation: PyOpenColorIO.CPUProcessor | Callable[[NDArray[numpy.float32]], NDArray[numpy.float32]], values: NDArray[numpy.float32], *, straight: bool = False, alpha_channel: int | None = None
) -> NDArray[numpy.float32]:
    """Transforms color without changing channel layout, auxiliary channels or alpha.

    Gray supplies neutral RGB, and red plus green supplies zero blue. Explicit alpha overrides
    inference from RGBA layout. Associated color at zero alpha retains its additive contribution.

    Returns:
        The transformed plane in the original channel layout.
    """
    colors, alpha = channel_indices(values.shape[-1], alpha_channel)
    native = isinstance(operation, PyOpenColorIO.CPUProcessor)
    if not values.size or not colors or (native and operation.isNoOp()):
        return numpy.array(values, dtype=numpy.float32, copy=True, order="C")
    if not native and alpha < 0 and values.shape[-1] <= 3:
        return numpy.ascontiguousarray(operation(numpy.array(values, dtype=numpy.float32, copy=True, order="C")), dtype=numpy.float32)
    out = numpy.empty(values.shape, dtype=numpy.float32)

    def transform(rows: "slice[int, int, None] | EllipsisType") -> None:
        held = out[rows]
        held[...] = values[rows]
        match held.shape[-1]:
            case 3 if native and alpha < 0:
                packed = held
            case _ if native and alpha < 0:
                packed = rgba(held, alpha_channel=alpha)[..., :3].copy()
            case _:
                packed = rgba(held, alpha_channel=alpha)
        color, coverage = packed[..., :3], held[..., alpha : alpha + 1].copy()
        weighted = alpha >= 0 and not straight
        if weighted:
            numpy.divide(color, coverage, out=color, where=coverage > 0.0)
        match operation:
            case PyOpenColorIO.CPUProcessor() if alpha < 0:
                operation.applyRGB(packed)
            case PyOpenColorIO.CPUProcessor():
                operation.applyRGBA(packed)
            case _:
                color[...] = operation(color)
        if weighted:
            numpy.multiply(color, coverage, out=color, where=coverage > 0.0)
        if packed is not held:
            held[..., colors] = color[..., : len(colors)]
        elif alpha >= 0:
            held[..., alpha : alpha + 1] = coverage

    if native and values.ndim > 1:
        map_row_bands(transform, values.shape[0], math.prod(values.shape[1:]))
    else:
        transform(...)
    return out


# --- [RECORDS]


def pack_array(values: object, /) -> tuple[tuple[int, ...], str, bytes]:
    """Packs an array of plain numbers without loss, as the `enc_hook` of a record that holds some.

    Returns:
        Shape, number type and packed bytes.

    Raises:
        NotImplementedError: The value is no array.
    """
    match values:
        case numpy.ndarray():
            return values.shape, values.dtype.str, bytes(imagecodecs.blosc2_encode(numpy.ascontiguousarray(values), typesize=values.itemsize))
        case _:
            raise NotImplementedError(type(values))


def unpack_array(_kind: type, held: object, /) -> "NDArray[numpy.generic[object]]":
    """Reads an array back that `pack_array` packed, as the `dec_hook` of such a record.

    Returns:
        Array, which takes no writes.

    Raises:
        ValueError: The bytes are cut short or of another form.
    """
    shape, kind, content = msgspec.convert(held, tuple[tuple[int, ...], str, bytes])
    try:
        return numpy.frombuffer(imagecodecs.blosc2_decode(content), kind).reshape(shape)
    except imagecodecs.Blosc2Error as error:
        raise ValueError(*error.args) from error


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
    "map_row_bands",
    "pack_array",
    "pixels",
    "premultiplied",
    "reduced",
    "rescaled",
    "resized",
    "rgba",
    "srgb_curve",
    "unassociated",
    "unpack_array",
]
