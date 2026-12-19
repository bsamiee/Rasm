"""Deterministic scene-linear image inputs and logical array digests."""

from collections.abc import Sequence
import hashlib
from typing import Literal

from expression.collections import seq
import numpy
from numpy.typing import NDArray

# --- [OPERATIONS] -----------------------------------------------------------------------


def digest_array(array: "numpy.ndarray[tuple[int, ...], numpy.dtype[numpy.generic[object]] | numpy.dtypes.StringDType[object]]", /) -> str:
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
            with numpy.nditer(elements, flags=("external_loop", "buffered"), order="C", buffersize=max(1, 256 * 1024 // array.itemsize)) as chunks:
                seq.iter(hasher.update)(numpy.ascontiguousarray(chunk).view(numpy.uint8).data for chunk in chunks)
    return hasher.hexdigest()


def synthetic_hdr_grid(
    height: int, width: int, /, *, channels: Literal[3, 4] = 3, gain: float = 2.0, edge_alpha: float = 1.0, strided: bool = False, denormal: bool = False, seed: int
) -> NDArray[numpy.float32]:
    """Generates a scene-linear plate with identical radiance across layouts and exact subnormal shadow bits."""
    rgba = channels == 4
    storage = numpy.empty((height, 2 * width if strided else width, 4 if rgba else 3), dtype=numpy.float32)
    plate = storage[:, ::2] if strided else storage
    y = numpy.linspace(0.0, 1.0, height, dtype=numpy.float32)[:, None]
    x = numpy.linspace(0.0, 1.0, width, dtype=numpy.float32)[None, :]
    workspace = numpy.empty(plate.shape[:2], dtype=numpy.float32)
    numpy.multiply(0.15 * numpy.sin(x * 12.0), numpy.cos(y * 8.0), out=workspace)
    numpy.add(0.04 + 0.85 * x, workspace, out=plate[..., 0])
    numpy.add(x * 9.0, y * 5.0, out=workspace)
    numpy.cos(workspace, out=workspace)
    numpy.multiply(0.20, workspace, out=workspace)
    numpy.add(0.05 + 0.70 * y, workspace, out=plate[..., 1])
    blue = plate[..., 2]
    numpy.add(x, y, out=workspace)
    numpy.multiply(0.5, workspace, out=workspace)
    numpy.subtract(1.0, workspace, out=workspace)
    numpy.multiply(0.60, workspace, out=workspace)
    numpy.add(0.06, workspace, out=blue)
    numpy.random.default_rng(seed).random(dtype=numpy.float32, out=workspace)
    numpy.multiply(workspace, 0.10, out=workspace)
    numpy.add(blue, workspace, out=blue)
    match rgba:
        case True:
            alpha = plate[..., 3]
            alpha.fill(edge_alpha)
            numpy.add((x - 0.5) ** 2, (y - 0.5) ** 2, out=workspace)
            numpy.copyto(alpha, numpy.float32(1.0), where=workspace < 0.45)
        case False:
            pass
    rgb = plate[..., :3]
    numpy.clip(rgb, 0.0, 1.0, out=rgb)
    numpy.multiply(rgb, numpy.float32(gain), out=rgb)
    match denormal:
        case True:
            subnormal_step = 2.0**-149
            rgb[: height // 8, : width // 8].view(numpy.uint32).fill(round(1e-40 / subnormal_step))
            highlights = rgb[height // 4 : height // 2, width // 4 : width // 2]
            numpy.multiply(highlights, numpy.float32(6.5), out=highlights)
        case False:
            pass
    return plate


def uniform_rgba(rgb: tuple[float, float, float], /, *, alpha: float = 1.0, shape: tuple[int, int] = (4, 4), premultiply: bool = False) -> NDArray[numpy.float32]:
    """Returns a writable float32 RGBA plate of one color and alpha."""
    scale = alpha if premultiply else 1.0
    return numpy.full((*shape, 4), (rgb[0] * scale, rgb[1] * scale, rgb[2] * scale, alpha), dtype=numpy.float32)


def swatch_row(colors: Sequence[tuple[float, ...]], /, *, rows: int = 4) -> NDArray[numpy.float32]:
    """Returns a writable plate with one column per color swatch."""
    swatches = numpy.asarray(colors, dtype=numpy.float32)
    row = swatches.reshape(len(colors), swatches.shape[-1])
    return numpy.broadcast_to(row, (rows, *row.shape)).copy()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["digest_array", "swatch_row", "synthetic_hdr_grid", "uniform_rgba"]
