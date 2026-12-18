"""Deterministic scene-linear image inputs and logical array digests."""

from collections.abc import Sequence
import hashlib
from typing import Literal

from expression.collections import seq
import numpy
from numpy.typing import NDArray

# --- [OPERATIONS] -----------------------------------------------------------------------


def digest_array(array: NDArray[numpy.generic[object]], /) -> str:
    """Computes a 64-bit BLAKE2b digest over shape, dtype, and fixed-width element bytes in C order."""
    match array.dtype:
        case numpy.dtypes.StringDType():
            raise ValueError("Variable-width strings store their contents outside the array's byte buffer")
        case dtype if dtype.hasobject:
            raise ValueError("Object arrays contain nondeterministic pointer bytes")
        case _:
            pass
    hasher = hashlib.blake2b(f"{array.shape}:{array.dtype}".encode(), digest_size=8)
    match array.nbytes, array.flags.c_contiguous:
        case 0, _:
            pass
        case _, True:
            hasher.update(numpy.asarray(array).reshape(-1).view(numpy.uint8).data)
        case _:
            elements = numpy.asarray(array).view(numpy.dtype((numpy.void, array.itemsize)))
            with numpy.nditer(elements, flags=("external_loop", "buffered"), op_flags=(("readonly", "contig"),), order="C", buffersize=max(1, 256 * 1024 // array.itemsize)) as chunks:
                seq.iter(hasher.update)(numpy.ascontiguousarray(chunk).view(numpy.uint8).data for chunk in chunks)
    return hasher.hexdigest()


def synthetic_hdr_grid(
    height: int, width: int, /, *, channels: Literal[3, 4] = 3, gain: float = 2.0, edge_alpha: float = 1.0, strided: bool = False, denormal: bool = False, seed: int
) -> NDArray[numpy.float32]:
    """Generates a fresh scene-linear float32 plate whose pixel values are independent of storage layout."""
    storage = numpy.empty((height, 2 * width if strided else width, channels), dtype=numpy.float32)
    plate = storage[:, ::2] if strided else storage
    y = numpy.linspace(0.0, 1.0, height, dtype=numpy.float32)[:, None]
    x = numpy.linspace(0.0, 1.0, width, dtype=numpy.float32)[None, :]
    plate[..., 0] = 0.04 + 0.85 * x + 0.15 * numpy.sin(x * 12.0) * numpy.cos(y * 8.0)
    plate[..., 1] = 0.05 + 0.70 * y + 0.20 * numpy.cos(x * 9.0 + y * 5.0)
    match channels:
        case 4:
            plate[..., 3] = numpy.where((x - 0.5) ** 2 + (y - 0.5) ** 2 < 0.45, numpy.float32(1.0), numpy.float32(edge_alpha))
        case 3:
            pass
    noise = numpy.random.default_rng(seed).random((height, width), dtype=numpy.float32)
    numpy.multiply(noise, 0.10, out=noise)
    numpy.add(0.06 + 0.60 * (1.0 - 0.5 * (x + y)), noise, out=plate[..., 2])
    rgb = plate[..., :3]
    numpy.clip(rgb, 0.0, 1.0, out=rgb)
    rgb *= numpy.float32(gain)
    match denormal:
        case True:
            rgb[: height // 8, : width // 8] = numpy.float32(1e-40)
            rgb[height // 4 : height // 2, width // 4 : width // 2] *= numpy.float32(6.5)
        case False:
            pass
    return plate


def uniform_rgba(rgb: tuple[float, float, float], /, *, alpha: float = 1.0, shape: tuple[int, int] = (4, 4), premultiply: bool = False) -> NDArray[numpy.float32]:
    """Returns a writable float32 RGBA plate of one color and alpha."""
    scale = alpha if premultiply else 1.0
    return numpy.full((*shape, 4), (rgb[0] * scale, rgb[1] * scale, rgb[2] * scale, alpha), dtype=numpy.float32)


def swatch_row(colors: Sequence[tuple[float, ...]], /, *, rows: int = 4) -> NDArray[numpy.float32]:
    """Returns rows of adjacent RGB or RGBA color swatches."""
    return numpy.tile(numpy.asarray(colors, dtype=numpy.float32)[None, ...], (rows, 1, 1))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["digest_array", "swatch_row", "synthetic_hdr_grid", "uniform_rgba"]
