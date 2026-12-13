"""Benchmarks of `rasm.imaging.files.documents`: 1920x1080 layered TIFF documents written per layer count, and render color written as Linear Raw DNG frames."""

from collections.abc import Callable
from functools import partial
from pathlib import Path

from expression import Some
import numpy
from numpy.typing import NDArray
import psdtags
import PyOpenColorIO
import pytest
import tifffile

from rasm.imaging.color.processors import basis, REC709_SCENE
from rasm.imaging.files.documents import Document, LayerGroup, LinearRaw, PixelLayer
from rasm.imaging.geometry.lenses import Optics
from rasm.testing import settled
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture, counted, written

# --- [CONSTANTS] ------------------------------------------------------------------------

_LAYERS = (pytest.param(1, id="layers=1"), pytest.param(32, id="layers=32"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _document(layers: int, /) -> Document:
    base = numpy.clip(synthetic_hdr_grid(1080, 1920, channels=3, seed=42) * 255.0, 0.0, 255.0).astype(numpy.uint8)
    alpha, mask = numpy.full(base.shape[:2], 255, dtype=numpy.uint8), numpy.full(base.shape[:2], 192, dtype=numpy.uint8)
    graded = tuple(PixelLayer(name=f"Grade {index}", color=base // 2, alpha=alpha, mask=Some(mask), opacity=0.75) for index in range(layers - 1))
    return Document(
        layers=(PixelLayer(name="Base", color=base, alpha=alpha), *((LayerGroup(name="Grades", layers=graded),) if graded else ())),
        composite=numpy.concatenate((base, alpha[..., None]), axis=-1),
        colorspace="sRGB - Display",
        density=72.0 / 0.0254,
    )


def _written(document: Document, path: Path, config: PyOpenColorIO.Config, /) -> Path:
    return settled(document.written(path, config))


def _read(path: Path, /) -> tuple[NDArray[numpy.uint8], tuple[str, ...]]:
    with tifffile.TiffFile(path) as tif:
        page = tif.pages[0]
        assert isinstance(page, tifffile.TiffPage)
        layers = psdtags.TiffImageSourceData.frombytes(page.tags["ImageSourceData"].value).layers.layers
        return page.asarray(), tuple(next(item.value for item in layer.info if isinstance(item, psdtags.PsdString)) for layer in layers)


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


@pytest.mark.parametrize("layers", _LAYERS)
def test_document_written(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, tmp_path: Path, layers: int) -> None:
    """Measures one layered document written as TIFF with its Photoshop layer data, read back by tifffile and psdtags with every layer in stack order."""
    document = _document(layers)
    run: Callable[[], Path] = partial(_written, document, tmp_path / "layered.tif", ocio_config)
    composite, names = _read(benchmark(run))
    numpy.testing.assert_array_equal(composite, document.composite)
    assert names == ("Base", *(("</Layer group>", *(f"Grade {index}" for index in range(layers - 1)), "Grades") if layers > 1 else ()))
    benchmark.extra_info |= {"digest": digest_array(composite), **written(run, calls=4), **counted(run, calls=4)}


def test_linear_raw_written(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, plate: NDArray[numpy.float32], tmp_path: Path) -> None:
    """Measures the color of an RGBA render written as a Linear Raw DNG, read back by tifffile with its pixels and XYZ-to-camera matrix intact."""
    matrix = settled(basis(ocio_config, REC709_SCENE))
    raw = LinearRaw(make="Blender", model="5.4.0", exposure=0.5, optics=Some(Optics(focal_length=0.05, f_number=2.8)))
    run: Callable[[], Path] = lambda: settled(raw.written(tmp_path / "frame.dng", plate[..., :3], matrix))
    with tifffile.TiffFile(benchmark(run)) as tif:
        page = tif.pages[0]
        assert isinstance(page, tifffile.TiffPage)
        stored, ratios = page.asarray(), numpy.asarray(page.tags["ColorMatrix1"].value, dtype=numpy.float64).reshape(-1, 2)
    assert page.photometric == tifffile.PHOTOMETRIC.LINEAR_RAW
    numpy.testing.assert_array_equal(stored, plate[..., :3])
    numpy.testing.assert_allclose((ratios[:, 0] / ratios[:, 1]).reshape(3, 3), numpy.linalg.inv(matrix), atol=1e-6)
    benchmark.extra_info |= {"digest": digest_array(stored), **written(run, calls=4), **counted(run, calls=4)}
