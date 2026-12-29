"""Seeded scene-linear plates and digests of arrays."""

import hashlib
from typing import Literal

import numpy
from numpy.typing import NDArray

# --- [OPERATIONS] -----------------------------------------------------------------------


def digest_array(array: "NDArray[numpy.generic[object]]", /) -> str:
    """Computes a 64-bit BLAKE2b digest of the shape, element type and elements in C order, one digest however the array lies in memory, each element as plain bytes, since numpy copies no padding of a record."""
    digest = hashlib.blake2b(f"{array.shape}:{array.dtype}".encode(), digest_size=8)
    digest.update(memoryview(numpy.ascontiguousarray(array.view(f"V{array.itemsize}"))))
    return digest.hexdigest()


def synthetic_hdr_grid(height: int, width: int, /, *, channels: Literal[3, 4] = 3, gain: float = 2.0, seed: int) -> NDArray[numpy.float32]:
    """Generates an opaque scene-linear plate of smooth gradients with seeded noise in blue, `gain` its brightest value."""
    y = numpy.linspace(0.0, 1.0, height, dtype=numpy.float32)[:, None]
    x = numpy.linspace(0.0, 1.0, width, dtype=numpy.float32)[None, :]
    plate = numpy.ones((height, width, channels), dtype=numpy.float32)
    plate[..., 0] = 0.04 + 0.85 * x + (0.15 * numpy.sin(x * 12.0)) * numpy.cos(y * 8.0)
    plate[..., 1] = 0.05 + 0.70 * y + 0.20 * numpy.cos(x * 9.0 + y * 5.0)
    plate[..., 2] = 0.06 + 0.60 * (1.0 - 0.5 * (x + y))
    plate[..., 2] += numpy.random.default_rng(seed).random((height, width), dtype=numpy.float32) * numpy.float32(0.10)
    rgb = plate[..., :3]
    numpy.clip(rgb, 0.0, 1.0, out=rgb)
    rgb *= numpy.float32(gain)
    return plate


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["digest_array", "synthetic_hdr_grid"]
