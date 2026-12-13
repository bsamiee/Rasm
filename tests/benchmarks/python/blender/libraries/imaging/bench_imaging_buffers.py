"""Benchmarks of `rasm.imaging.files.buffers`: straight display plates coded to integer depths by rounding and by Floyd-Steinberg diffusion, and plates crossing into OpenImageIO buffers and back."""

from collections.abc import Callable
from functools import partial
from typing import Literal

import numpy
from numpy.typing import NDArray
import pytest

from rasm.imaging.files.buffers import associated, Coding, Depth, IntegerDepth, unassociated
from rasm.testing import settled
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture, counted

# --- [CONSTANTS] ------------------------------------------------------------------------

_CODINGS = (pytest.param(Coding.ROUNDED, id="coding=rounded"), pytest.param(Coding.DIFFUSED, id="coding=diffused"))
_DEPTHS = (pytest.param(Depth.UINT8, id="depth=uint8"), pytest.param(Depth.UINT16, id="depth=uint16"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _coded(depth: IntegerDepth, coding: Coding, plane: NDArray[numpy.float32], /) -> NDArray[numpy.uint8 | numpy.uint16]:
    return settled(coding.coded(plane, depth))


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


@pytest.mark.parametrize("depth", _DEPTHS)
@pytest.mark.parametrize("coding", _CODINGS)
def test_depth_coded(benchmark: BenchmarkFixture, shape: tuple[int, int], coding: Coding, depth: IntegerDepth) -> None:
    """Measures a straight display RGBA plate coded at an integer depth, alpha rounded and each color channel's mean light kept within half a code."""
    plane = synthetic_hdr_grid(*shape, channels=4, gain=1.0, edge_alpha=0.0, seed=42)
    run: Callable[[], NDArray[numpy.uint8 | numpy.uint16]] = partial(_coded, depth, coding, plane)
    codes = benchmark(run)
    levels = float(numpy.iinfo(codes.dtype).max)
    assert codes.dtype == numpy.dtype(numpy.uint8 if depth is Depth.UINT8 else numpy.uint16)
    numpy.testing.assert_array_equal(codes[..., 3], numpy.rint(plane[..., 3] * numpy.float32(levels)))
    numpy.testing.assert_allclose(codes[..., :3].mean(axis=(0, 1), dtype=numpy.float64) / levels, plane[..., :3].mean(axis=(0, 1), dtype=numpy.float64), atol=0.5 / levels)
    benchmark.extra_info |= {"digest": digest_array(codes), **counted(run, calls=4)}


@pytest.mark.parametrize("height,width", [pytest.param(1080, 1920, id="size=1920x1080"), pytest.param(2160, 3840, id="size=3840x2160")])
@pytest.mark.parametrize("channels", [pytest.param(4, id="alpha=yes"), pytest.param(3, id="alpha=no")])
def test_buffer_numpy_roundtrip(benchmark: BenchmarkFixture, channels: Literal[3, 4], height: int, width: int) -> None:
    """Measures a plate crossing into OpenImageIO buffers and back through `get_pixels` twice, unassociated and associated again, arriving unchanged."""
    plate = synthetic_hdr_grid(height, width, channels=channels, edge_alpha=0.0, seed=42)
    run: Callable[[], NDArray[numpy.float32]] = lambda: associated(unassociated(plate))
    returned = benchmark(run)
    numpy.testing.assert_array_equal(returned, plate)
    benchmark.extra_info |= {"digest": digest_array(returned), **counted(run, calls=4)}
