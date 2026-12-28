"""Scene-linear EXR delivery and review reads."""

from functools import partial
from pathlib import Path

from expression import Some
import numpy
from numpy.typing import NDArray
import OpenEXR
import PyOpenColorIO
import pytest

from rasm.rasters.color.processors import REC709_SCENE
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.formats import Deflate, Storage
from rasm.rasters.files.images import ImageFile, read_file
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, written
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("depth", [Depth.HALF, Depth.FLOAT], ids=lambda depth: f"depth={depth.name.lower()}")
def test_deliver_zip_exr(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, render_plate: NDArray[numpy.float32], tmp_path: Path, depth: Depth) -> None:
    """Deliver a half- or full-float render through the public writer."""
    delivery = ImageFile(pixels=render_plate, colorspace=REC709_SCENE)
    storage = Storage(depth=depth, compression=Some(Deflate()))
    path = tmp_path / "shot.exr"

    def deliver() -> Path:
        return settled(delivery.written(path, storage, {}, ocio_config))

    fresh_path = partial(path.unlink, missing_ok=True)
    stored = benchmark.pedantic(deliver, setup=fresh_path, rounds=8)
    with OpenEXR.File(str(stored)) as file:
        assert file.header()["compression"] == OpenEXR.ZIP_COMPRESSION
        pixels = file.channels()["RGBA"].pixels
        expected_dtype = {Depth.HALF: numpy.float16, Depth.FLOAT: numpy.float32}[depth]
        assert pixels.dtype == numpy.dtype(expected_dtype)
        numpy.testing.assert_array_equal(pixels, render_plate.astype(expected_dtype))
    file_bytes = path.stat().st_size
    fresh_path()
    benchmark.extra_info.update(digest=digest_array(pixels), exr_bytes=file_bytes, **written(deliver, calls=1))


def test_read_warm_zip_exr(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, render_plate: NDArray[numpy.float32], tmp_path: Path) -> None:
    """Open a render written by another implementation with its file pages resident."""
    path = tmp_path / "shot.exr"
    encoded = render_plate.astype(numpy.float16)
    OpenEXR.File({"compression": OpenEXR.ZIP_COMPRESSION}, {"RGBA": encoded}).write(str(path))
    settled(read_file(path, ocio_config, colorspace=Some(REC709_SCENE)))
    decoded = settled(benchmark(read_file, path, ocio_config, colorspace=Some(REC709_SCENE)))
    numpy.testing.assert_array_equal(decoded.pixels, encoded.astype(numpy.float32))
    benchmark.extra_info["digest"] = digest_array(decoded.pixels)
