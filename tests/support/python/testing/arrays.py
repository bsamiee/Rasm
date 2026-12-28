"""Deterministic scene-linear image inputs and logical array digests."""

import hashlib
from typing import Literal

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
            elements = numpy.asarray(array).view((numpy.void, array.itemsize))
            with numpy.nditer(elements, flags=("external_loop", "buffered"), order="C", buffersize=max(1, 256 * 1024 // array.itemsize)) as chunks:
                for chunk in chunks:
                    hasher.update(numpy.ascontiguousarray(chunk).view(numpy.uint8).data)
    return hasher.hexdigest()


def synthetic_hdr_grid(height: int, width: int, /, *, channels: Literal[3, 4] = 3, gain: float = 2.0, seed: int) -> NDArray[numpy.float32]:
    """Generates an opaque scene-linear plate of smooth gradients with seeded noise in blue, `gain` its brightest value."""
    y = numpy.linspace(0.0, 1.0, height, dtype=numpy.float32)[:, None]
    x = numpy.linspace(0.0, 1.0, width, dtype=numpy.float32)[None, :]
    plate = numpy.ones((height, width, channels), dtype=numpy.float32)
    plate[..., 0] = 0.04 + 0.85 * x + (0.15 * numpy.sin(x * 12.0)) * numpy.cos(y * 8.0)
    plate[..., 1] = 0.05 + 0.70 * y + 0.20 * numpy.cos(x * 9.0 + y * 5.0)
    plate[..., 2] = 0.06 + 0.60 * (1.0 - 0.5 * (x + y))
    plate[..., 2] += numpy.random.default_rng(seed).random((height, width), dtype=numpy.float32) * numpy.float32(0.10)
    plate[..., :3] = numpy.clip(plate[..., :3], 0.0, 1.0) * numpy.float32(gain)
    return plate


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["digest_array", "synthetic_hdr_grid"]
