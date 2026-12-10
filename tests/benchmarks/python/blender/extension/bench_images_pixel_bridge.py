"""Benchmarks for Blender image buffer transfer and OpenImageIO EXR round-trips."""

from pathlib import Path
from typing import Literal

import bpy
import numpy as np
import numpy.typing as npt
import pytest

from rasm.blender_host.bench.scenes import build_hdr_plate_image
from rasm.blender_host.pixels import read_exr, write_exr
from rasm.blender_host.plugin import datablock_counts
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

_PLATES = (pytest.param(512, 512, id="easy-512x512"), pytest.param(1080, 1920, id="mid-1920x1080"), pytest.param(2160, 3840, id="hard-3840x2160"))

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("height,width", _PLATES)
@pytest.mark.parametrize("method", ["foreach", "slice"])
def test_bench_image_pixel_bridge(benchmark: BenchmarkFixture, height: int, width: int, method: Literal["foreach", "slice"]) -> None:
    """Compares preallocated foreach transfer against Blender RNA slice copying."""
    before_ids = datablock_counts()
    image, source = build_hdr_plate_image(f"BenchPlate_{width}x{height}", height, width)
    scratch = np.empty(source.size, dtype=np.float32)

    def foreach() -> npt.NDArray[np.float32]:
        image.pixels.foreach_get(scratch)
        image.pixels.foreach_set(scratch)
        return scratch.reshape(source.shape)

    def sliced() -> npt.NDArray[np.float32]:
        values = image.pixels[:]
        image.pixels[:] = values
        return np.asarray(values, dtype=np.float32).reshape(source.shape)

    try:
        actual = benchmark(foreach if method == "foreach" else sliced)
        np.testing.assert_array_equal(actual, source)
        benchmark.extra_info.update(digest=digest_array(actual), transferred_bytes=2 * source.nbytes, pixels=width * height)
    finally:
        bpy.data.images.remove(image)
    assert datablock_counts() == before_ids


@pytest.mark.parametrize("height,width", _PLATES)
def test_bench_image_exr_bridge_roundtrip(benchmark: BenchmarkFixture, tmp_path: Path, height: int, width: int) -> None:
    """Measures Blender image read, full-float EXR write, and EXR readback."""
    before_ids = datablock_counts()
    image, source = build_hdr_plate_image(f"BenchExr_{width}x{height}", height, width)
    scratch = np.empty_like(source)
    flat = scratch.reshape(-1)
    exr_path = tmp_path / "bridge.exr"

    def run() -> npt.NDArray[np.float32]:
        image.pixels.foreach_get(flat)
        write_exr(exr_path, scratch)
        return read_exr(exr_path)

    try:
        actual = benchmark(run)
        np.testing.assert_array_equal(actual, source)
        benchmark.extra_info.update(digest=digest_array(actual), transferred_bytes=3 * source.nbytes, pixels=width * height)
    finally:
        bpy.data.images.remove(image)
    assert datablock_counts() == before_ids
