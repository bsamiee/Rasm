"""Benchmarks of `rasm.imaging.files.images`: OpenEXR plates written and read per codec, precision, and size, with bytes written per file."""

from collections.abc import Callable
from functools import partial
from pathlib import Path

from expression import Some
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO
import pytest

from rasm.imaging.color.processors import REC709_SCENE
from rasm.imaging.files.buffers import Depth
from rasm.imaging.files.formats import Codec, Compression, Deflate, Dwa, Plain, Storage
from rasm.imaging.files.images import ImageFile, read_file
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted, written
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_CODECS = (
    pytest.param(Depth.HALF, Deflate(), id="codec=zip-half"),
    pytest.param(Depth.FLOAT, Deflate(), id="codec=zip-float"),
    pytest.param(Depth.HALF, Dwa(), id="codec=dwaa-half"),
    pytest.param(Depth.HALF, Plain(codec=Codec.PIZ), id="codec=piz-half"),
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _written(config: PyOpenColorIO.Config, plate: NDArray[numpy.float32], depth: Depth, compression: Compression, path: Path, /) -> Path:
    return settled(ImageFile(pixels=plate, colorspace=REC709_SCENE).written(path, Storage(depth=depth, compression=Some(compression)), {"Bench": "exr"}, config))


def _read(config: PyOpenColorIO.Config, path: Path, /) -> ImageFile:
    return settled(read_file(path, config, colorspace=Some(REC709_SCENE)))


def _checked(read: ImageFile, plate: NDArray[numpy.float32], depth: Depth, compression: Compression, /) -> str:
    stored = plate.astype(numpy.float16).astype(numpy.float32) if depth is Depth.HALF else plate
    assert read.header.format == OpenImageIO.TypeDesc(depth.basetype)
    assert read.header.get_string_attribute("compression") == str(compression.attributes[0][2]).partition(":")[0]
    match compression.lossy:
        case True:
            numpy.testing.assert_allclose(read.pixels, stored, atol=0.03, rtol=0.05)
        case False:
            numpy.testing.assert_array_equal(read.pixels, stored)
    return digest_array(read.pixels)


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("depth,compression", _CODECS)
def test_image_written(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, plate: NDArray[numpy.float32], tmp_path: Path, depth: Depth, compression: Compression) -> None:
    """Measures one RGBA plate encoded and committed as an EXR file, with the storage bytes the write costs."""
    run: Callable[[], Path] = partial(_written, ocio_config, plate, depth, compression, tmp_path / "plate.exr")
    path = benchmark(run)
    benchmark.extra_info |= {"digest": _checked(_read(ocio_config, path), plate, depth, compression), **written(run, calls=4), **counted(run, calls=4)}


@pytest.mark.parametrize("depth,compression", _CODECS)
def test_image_read(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, plate: NDArray[numpy.float32], tmp_path: Path, depth: Depth, compression: Compression) -> None:
    """Measures one EXR file decoded to float32 RGBA with its colorspace."""
    run: Callable[[], ImageFile] = partial(_read, ocio_config, _written(ocio_config, plate, depth, compression, tmp_path / "plate.exr"))
    benchmark.extra_info |= {"digest": _checked(benchmark(run), plate, depth, compression), **counted(run, calls=4)}
