"""Read a full-resolution HDR plate for render review."""

from functools import partial

import bpy
import numpy
import pytest

from rasm.image_data.pixels import read_pixels
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture, counted
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("size", [pytest.param((2160, 3840), id="buffer=fresh-size=3840x2160")])
def test_pixels_read(benchmark: BenchmarkFixture, size: tuple[int, int]) -> None:
    """Measure a full image read into a fresh pixel array."""
    height, width = size
    plate = synthetic_hdr_grid(height, width, channels=4, seed=42)
    image = bpy.data.images.new("Read", width, height, alpha=True, float_buffer=True)
    image.pixels.foreach_set(memoryview(plate.reshape(-1)))
    read = partial(read_pixels, image)
    try:
        plane = settled(benchmark(read))
        numpy.testing.assert_array_equal(plane, plate[::-1])
        benchmark.extra_info |= {"digest": digest_array(plane), **counted(read, calls=4)}
    finally:
        bpy.data.images.remove(image)
