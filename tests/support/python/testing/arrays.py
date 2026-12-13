"""Deterministic scene-linear image inputs and logical array digests."""

from collections.abc import Sequence
import hashlib
from typing import Literal

import numpy
from numpy.typing import NDArray

# --- [TYPES] ----------------------------------------------------------------------------

type _Array = NDArray[numpy.generic[object]]

# --- [OPERATIONS] -----------------------------------------------------------------------


def digest_array(array: _Array, /) -> str:
    """Computes a deterministic 64-bit BLAKE2b digest over array shape, dtype, and logical bytes."""
    match array.dtype.hasobject:
        case True:
            raise ValueError("Object arrays contain nondeterministic pointer bytes")
        case False:
            pass
    hasher = hashlib.blake2b(digest_size=8)
    hasher.update(f"{array.shape}:{array.dtype}".encode())
    hasher.update(numpy.ascontiguousarray(array).view(numpy.uint8).data)
    return hasher.hexdigest()


def synthetic_hdr_grid(
    height: int, width: int, /, *, channels: Literal[3, 4] = 3, gain: float = 2.0, edge_alpha: float = 1.0, strided: bool = False, denormal: bool = False, seed: int
) -> NDArray[numpy.float32]:
    """Generates fresh scene-linear float32 plates with controlled radiance, alpha, layout, and subnormal stress."""
    source_h, source_w = (2 * height, 2 * width) if strided else (height, width)
    rng = numpy.random.default_rng(seed)
    y = numpy.linspace(0.0, 1.0, source_h, dtype=numpy.float32)[:, None]
    x = numpy.linspace(0.0, 1.0, source_w, dtype=numpy.float32)[None, :]
    rgb = (
        0.04 + 0.85 * x + 0.15 * numpy.sin(x * 12.0) * numpy.cos(y * 8.0),
        0.05 + 0.70 * y + 0.20 * numpy.cos(x * 9.0 + y * 5.0),
        0.06 + 0.60 * (1.0 - 0.5 * (x + y)) + 0.10 * rng.random((source_h, source_w), dtype=numpy.float32),
    )
    alpha = (numpy.where((x - 0.5) ** 2 + (y - 0.5) ** 2 < 0.45, 1.0, edge_alpha),) if channels == 4 else ()
    plate = numpy.stack((*tuple(numpy.clip(component, 0.0, 1.0) * numpy.float32(gain) for component in rgb), *alpha), axis=-1, dtype=numpy.float32)
    match denormal:
        case True:
            plate[: source_h // 8, : source_w // 8, :3] = numpy.float32(1e-40)
            plate[source_h // 4 : source_h // 2, source_w // 4 : source_w // 2, :3] *= numpy.float32(6.5)
        case False:
            pass
    return plate[::2, ::2] if strided else plate


def uniform_rgba(rgb: tuple[float, float, float], /, *, alpha: float = 1.0, shape: tuple[int, int] = (4, 4), premultiply: bool = False) -> NDArray[numpy.float32]:
    """Returns a writable float32 RGBA plate of one color and alpha."""
    scale = alpha if premultiply else 1.0
    return numpy.full((*shape, 4), (rgb[0] * scale, rgb[1] * scale, rgb[2] * scale, alpha), dtype=numpy.float32)


def swatch_row(colors: Sequence[tuple[float, ...]], /, *, rows: int = 4) -> NDArray[numpy.float32]:
    """Returns rows of adjacent RGB or RGBA color swatches."""
    return numpy.tile(numpy.asarray(colors, dtype=numpy.float32)[None, ...], (rows, 1, 1))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["digest_array", "swatch_row", "synthetic_hdr_grid", "uniform_rgba"]
