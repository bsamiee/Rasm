"""Pixel transfer between float Blender images and float32 planes through the `rasm.blender.data` read and fill, from an in-cache plate to a 4K plate past the cache."""

from functools import partial

import numpy
import pytest

from rasm.blender.data.ids.images import filled, pixels, read_pixels_into
from rasm.blender_host.bench.scenes import build_hdr_plate_image
from rasm.blender_host.telemetry import datablock_counts
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture, counted
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.parametrize("height,width", [pytest.param(512, 512, id="size=512x512"), pytest.param(1080, 1920, id="size=1920x1080"), pytest.param(2160, 3840, id="size=3840x2160")])

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("reuse", [pytest.param(False, id="buffer=fresh"), pytest.param(True, id="buffer=reused")])
def test_pixels_read(benchmark: BenchmarkFixture, height: int, width: int, *, reuse: bool) -> None:
    """Measures the native read of an RGBA image into a newly allocated or caller-owned float32 plane."""
    image, plate = build_hdr_plate_image(f"Read {width}x{height}", height, width)
    before = datablock_counts()
    destination = numpy.empty_like(plate) if reuse else None
    read = partial(pixels, image) if destination is None else partial(read_pixels_into, image, destination)

    plane = settled(benchmark(read))
    numpy.testing.assert_array_equal(plane, plate)
    assert destination is None or plane is destination
    assert datablock_counts() == before
    benchmark.extra_info |= {"digest": digest_array(plane), **counted(read, calls=4)}


def test_pixels_filled(benchmark: BenchmarkFixture, height: int, width: int) -> None:
    """Measures the flip and `foreach_set` fill of a float RGBA image from a top-first plane over another plate's pixels."""
    image, original = build_hdr_plate_image(f"Fill {width}x{height}", height, width, seed=7)
    plate = synthetic_hdr_grid(height, width, channels=4, seed=42)
    before = datablock_counts()
    fill = partial(filled, image, plate)

    def reset() -> None:
        settled(filled(image, original[::-1]))

    settled(benchmark.pedantic(fill, setup=reset, rounds=30, warmup_rounds=1))
    written = settled(pixels(image))
    numpy.testing.assert_array_equal(written, plate[::-1])
    assert datablock_counts() == before
    benchmark.extra_info["digest"] = digest_array(written)
