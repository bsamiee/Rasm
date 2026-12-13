"""Pixel transfer between float Blender images and float32 planes through the `rasm.blender.data` read and fill, from an in-cache plate to a 4K plate past the cache."""

from functools import partial

import numpy as np
import pytest

from rasm.blender.data import filled, pixels
from rasm.blender_host.bench.scenes import build_hdr_plate_image
from rasm.blender_host.plugin import datablock_counts
from rasm.testing import settled
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture, counted

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = (
    pytest.mark.usefixtures("release_benchmark_data"),
    pytest.mark.parametrize(("height", "width"), [pytest.param(512, 512, id="size=512x512"), pytest.param(1080, 1920, id="size=1920x1080"), pytest.param(2160, 3840, id="size=3840x2160")]),
)

# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


def test_pixels_read(benchmark: BenchmarkFixture, height: int, width: int) -> None:
    """Measures the `foreach_get` read of a float RGBA image into a fresh bottom-first plane."""
    image, plate = build_hdr_plate_image(f"Read {width}x{height}", height, width)
    before = datablock_counts()
    read = partial(pixels, image)

    plane = settled(benchmark(read))
    np.testing.assert_array_equal(plane, plate)
    assert datablock_counts() == before
    benchmark.extra_info |= {"digest": digest_array(plane), **counted(read, calls=4)}


def test_pixels_filled(benchmark: BenchmarkFixture, height: int, width: int) -> None:
    """Measures the flip and `foreach_set` fill of a float RGBA image from a top-first plane over another plate's pixels."""
    image, _ = build_hdr_plate_image(f"Fill {width}x{height}", height, width, seed=7)
    plate = synthetic_hdr_grid(height, width, channels=4, seed=42)
    before = datablock_counts()
    fill = partial(filled, image, plate)

    settled(benchmark(fill))
    written = settled(pixels(image))
    np.testing.assert_array_equal(written, plate[::-1])
    assert datablock_counts() == before
    benchmark.extra_info |= {"digest": digest_array(written), **counted(fill, calls=4)}
