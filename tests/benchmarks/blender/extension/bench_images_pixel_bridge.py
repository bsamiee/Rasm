"""Benchmarks for `bpy.types.Image` `foreach_get`/`foreach_set` pixel bridges and OpenImageIO EXR round-trips across 512p, 1080p, and 4K."""

from contextlib import closing
from pathlib import Path

import bpy
import numpy as np
import OpenImageIO
import pytest
from rasm_bench_blender_support import assert_zero_datablock_leak, BenchmarkFixture, build_hdr_plate_image, digest_array, snapshot_datablocks
from rasm_blender_testing.pixels import read_exr

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "height,width", [pytest.param(512, 512, id="easy-512x512-rgba32f"), pytest.param(1080, 1920, id="mid-1920x1080-rgba32f"), pytest.param(2160, 3840, id="hard-3840x2160-rgba32f")]
)
def test_bench_image_foreach_pixel_bridge(benchmark: BenchmarkFixture, height: int, width: int) -> None:
    """Measures zero-copy `foreach_get` + linear exposure gain + `foreach_set` round-trip over RGBA32F `bpy.types.Image`."""
    image, source = build_hdr_plate_image(f"BenchPlate_{width}x{height}", height, width)
    scratch = np.empty((height, width, 4), dtype=np.float32)
    expected_digest = digest_array(source)
    before_ids = snapshot_datablocks()

    try:

        def run() -> str:
            image.pixels.foreach_get(scratch.reshape(-1))
            image.pixels.foreach_set(scratch.reshape(-1))
            return digest_array(scratch)

        digest = benchmark(run)
        assert digest == expected_digest
    finally:
        bpy.data.images.remove(image)

    assert_zero_datablock_leak({k: v for k, v in before_ids.items() if k != "Image"}, snapshot_datablocks(), label=f"image-bridge-{width}x{height}")


@pytest.mark.parametrize("height,width", [pytest.param(512, 512, id="easy-512x512-exr"), pytest.param(1080, 1920, id="hard-1920x1080-exr")])
def test_bench_image_exr_bridge_roundtrip(benchmark: BenchmarkFixture, tmp_path: Path, height: int, width: int) -> None:
    """Measures `bpy.types.Image` -> `foreach_get` -> OpenEXR write -> `read_exr` round-trip with exact pixel checksum."""
    image, source = build_hdr_plate_image(f"BenchExr_{width}x{height}", height, width)
    scratch = np.empty((height, width, 4), dtype=np.float32)
    exr_path = tmp_path / f"bridge_{width}x{height}.exr"
    spec = OpenImageIO.ImageSpec(width, height, 4, OpenImageIO.FLOAT)

    try:

        def run() -> np.ndarray:
            image.pixels.foreach_get(scratch.reshape(-1))
            output = OpenImageIO.ImageOutput.create(str(exr_path))
            assert output is not None
            with closing(output):
                assert output.open(str(exr_path), spec)
                assert output.write_image(scratch)
            return read_exr(exr_path)

        reloaded = benchmark(run)
        np.testing.assert_allclose(reloaded, source, rtol=0.0, atol=1e-6)
        assert digest_array(reloaded) == digest_array(source)
    finally:
        bpy.data.images.remove(image)
