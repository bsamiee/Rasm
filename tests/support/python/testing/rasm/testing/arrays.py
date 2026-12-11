"""Deterministic scene-linear image inputs and logical array digests."""

from collections.abc import Sequence
import hashlib
from typing import Literal

import numpy as np
import numpy.typing as npt

# --- [TYPES] ----------------------------------------------------------------------------

type _Array = npt.NDArray[np.generic[object]]

# --- [OPERATIONS] -----------------------------------------------------------------------


def digest_array(array: _Array, /) -> str:
    """Computes a deterministic 64-bit BLAKE2b digest over array shape, dtype, and logical bytes."""
    if array.dtype.hasobject:
        raise ValueError("Object arrays contain nondeterministic pointer bytes")
    hasher = hashlib.blake2b(digest_size=8)
    hasher.update(f"{array.shape}:{array.dtype}".encode())
    hasher.update(np.ascontiguousarray(array).view(np.uint8).data)
    return hasher.hexdigest()


def synthetic_hdr_grid(
    height: int, width: int, /, *, channels: Literal[3, 4] = 3, gain: float = 2.0, edge_alpha: float = 1.0, strided: bool = False, denormal: bool = False, seed: int
) -> npt.NDArray[np.float32]:
    """Generates fresh scene-linear float32 plates with controlled radiance, alpha, layout, and subnormal stress."""
    source_h, source_w = (2 * height, 2 * width) if strided else (height, width)
    rng = np.random.default_rng(seed)
    y = np.linspace(0.0, 1.0, source_h, dtype=np.float32)[:, None]
    x = np.linspace(0.0, 1.0, source_w, dtype=np.float32)[None, :]
    rgb = (
        0.04 + 0.85 * x + 0.15 * np.sin(x * 12.0) * np.cos(y * 8.0),
        0.05 + 0.70 * y + 0.20 * np.cos(x * 9.0 + y * 5.0),
        0.06 + 0.60 * (1.0 - 0.5 * (x + y)) + 0.10 * rng.random((source_h, source_w), dtype=np.float32),
    )
    alpha = (np.where((x - 0.5) ** 2 + (y - 0.5) ** 2 < 0.45, 1.0, edge_alpha),) if channels == 4 else ()
    plate = np.stack((*tuple(np.clip(component, 0.0, 1.0) * np.float32(gain) for component in rgb), *alpha), axis=-1, dtype=np.float32)
    if denormal:
        plate[: source_h // 8, : source_w // 8, :3] = np.float32(1e-40)
        plate[source_h // 4 : source_h // 2, source_w // 4 : source_w // 2, :3] *= np.float32(6.5)
    return plate[::2, ::2] if strided else plate


def uniform_rgba(rgb: tuple[float, float, float], /, *, alpha: float = 1.0, shape: tuple[int, int] = (4, 4), premultiply: bool = False) -> npt.NDArray[np.float32]:
    """Returns a writable float32 RGBA plate of one color and alpha."""
    scale = alpha if premultiply else 1.0
    return np.full((*shape, 4), (rgb[0] * scale, rgb[1] * scale, rgb[2] * scale, alpha), dtype=np.float32)


def swatch_row(colors: Sequence[tuple[float, ...]], /, *, rows: int = 4) -> npt.NDArray[np.float32]:
    """Returns rows of adjacent RGB or RGBA color swatches."""
    return np.tile(np.asarray(colors, dtype=np.float32)[None, ...], (rows, 1, 1))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["digest_array", "swatch_row", "synthetic_hdr_grid", "uniform_rgba"]
