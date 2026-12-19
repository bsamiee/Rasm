"""OpenEXR encoding and cached decoding across delivery codecs, precision, and frame sizes."""

from pathlib import Path

from expression import Some
import numpy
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

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("shape,depth,compression", _EXR)
@pytest.mark.parametrize("encode", [pytest.param(True, id="operation=encode"), pytest.param(False, id="operation=decode-warm")])
def test_openexr(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, shape: tuple[int, int], tmp_path: Path, depth: Depth, compression: Compression, *, encode: bool) -> None:
    """Measure encoding or warm decoding of the same EXR plate and storage profile."""
    plate = synthetic_hdr_grid(*shape, channels=4, edge_alpha=0.0, seed=42)
    file = ImageFile(pixels=plate, colorspace=REC709_SCENE)
    storage = Storage(depth=depth, compression=Some(compression))
    path = tmp_path / "plate.exr"

    def write() -> Path:
        return settled(file.written(path, storage, {"Bench": "exr"}, ocio_config))

    def read() -> ImageFile:
        return settled(read_file(path, ocio_config, colorspace=Some(REC709_SCENE)))

    match encode:
        case True:
            benchmark(write)
            result = read()
            benchmark.extra_info.update(exr_bytes=path.stat().st_size, **written(write, calls=4), **counted(write, calls=4))
        case False:
            write()
            read()
            result = benchmark(read)
            benchmark.extra_info.update(counted(read, calls=4))
    stored = plate.astype(numpy.float16).astype(numpy.float32) if depth is Depth.HALF else plate
    assert result.header.format == OpenImageIO.TypeDesc(depth.basetype)
    codec = result.header.get_string_attribute("compression")
    assert codec == str(compression.attributes[0][2]).partition(":")[0]
    match compression.lossy:
        case True:
            numpy.testing.assert_allclose(result.pixels, stored, atol=0.03, rtol=0.05)
        case False:
            numpy.testing.assert_array_equal(result.pixels, stored)
    benchmark.extra_info.update(digest=digest_array(result.pixels), compression=codec)
