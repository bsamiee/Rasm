"""Pixels of an image Blender holds, which a review and every preview drawn from a painted image read first."""

from functools import partial

import bpy
import numpy

from rasm.image_data.pixels import read_pixels
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture, traced
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_pixels_read(benchmark: BenchmarkFixture) -> None:
    """Copies a 3840 by 2160 float image, its rows top first."""
    height, width = 2160, 3840
    plate = synthetic_hdr_grid(height, width, channels=4, seed=42)
    image = bpy.data.images.new("Read", width, height, alpha=True, float_buffer=True)
    try:
        image.pixels.foreach_set(memoryview(plate.reshape(-1)))
        read = partial(read_pixels, image)
        plane = settled(benchmark(read))
        numpy.testing.assert_array_equal(plane, plate[::-1])
        benchmark.extra_info |= {"digest": digest_array(plane), **traced(read)}
    finally:
        bpy.data.images.remove(image)
