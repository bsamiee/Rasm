"""OpenEXR encoding and cached decoding across delivery codecs, precision, and frame sizes."""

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
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture, counted, written
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_EXR = (
    pytest.param((256, 256), Depth.HALF, Deflate(), id="size=256x256-codec=zip-half"),
    pytest.param((1080, 1920), Depth.HALF, Deflate(), id="size=1920x1080-codec=zip-half"),
    pytest.param((1080, 1920), Depth.FLOAT, Deflate(), id="size=1920x1080-codec=zip-float"),
    pytest.param((1080, 1920), Depth.HALF, Dwa(), id="size=1920x1080-codec=dwaa-half"),
    pytest.param((1080, 1920), Depth.HALF, Plain(codec=Codec.PIZ), id="size=1920x1080-codec=piz-half"),
    pytest.param((2160, 3840), Depth.HALF, Deflate(), id="size=3840x2160-codec=zip-half"),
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


@pytest.mark.parametrize("shape,depth,compression", _EXR)
def test_image_written(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, shape: tuple[int, int], tmp_path: Path, depth: Depth, compression: Compression) -> None:
    """Measures one RGBA plate encoded and committed as an EXR file, with the storage bytes the write costs."""
    plate = synthetic_hdr_grid(*shape, channels=4, edge_alpha=0.0, seed=42)
    run: Callable[[], Path] = partial(_written, ocio_config, plate, depth, compression, tmp_path / "plate.exr")
    path = benchmark(run)
    benchmark.extra_info |= {"digest": _checked(_read(ocio_config, path), plate, depth, compression), "exr_bytes": path.stat().st_size, **written(run, calls=4), **counted(run, calls=4)}


@pytest.mark.parametrize("shape,depth,compression", _EXR)
def test_image_read_warm(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, shape: tuple[int, int], tmp_path: Path, depth: Depth, compression: Compression) -> None:
    """Measures cached EXR decoding to float32 RGBA with its colorspace."""
    plate = synthetic_hdr_grid(*shape, channels=4, edge_alpha=0.0, seed=42)
    path = _written(ocio_config, plate, depth, compression, tmp_path / "plate.exr")
    run: Callable[[], ImageFile] = partial(_read, ocio_config, path)
    run()
    benchmark.extra_info |= {"digest": _checked(benchmark(run), plate, depth, compression), **counted(run, calls=4)}
