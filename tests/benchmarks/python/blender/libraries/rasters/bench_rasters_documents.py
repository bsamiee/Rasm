"""Layered TIFF and linear raw DNG delivery."""

from functools import partial
from pathlib import Path

from expression import Some
import numpy
from numpy.typing import NDArray
import psdtags
import PyOpenColorIO
import pytest
import tifffile

from rasm.rasters.camera.lenses import Optics
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ
from rasm.rasters.files.documents import Document, LayerGroup, LinearRaw, PixelLayer
from rasm.rasters.files.exif import Camera
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, written
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("render_size,layers", [pytest.param((1080, 1920), 12, id="size=1920x1080-layers=12"), pytest.param((2160, 3840), 4, id="size=3840x2160-layers=4")])
def test_deliver_layered_tiff(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, render_plate: NDArray[numpy.float32], tmp_path: Path, layers: int) -> None:
    """Write a compositing stack with distinct images, masks, and opacities in its group."""
    coverage = render_plate[..., 3:4]
    straight = numpy.divide(render_plate[..., :3], coverage, out=numpy.zeros_like(render_plate[..., :3]), where=coverage > 0)
    base = numpy.rint(numpy.clip(straight * 0.75, 0, 1) * 255).astype(numpy.uint8)
    alpha = numpy.rint(coverage[..., 0] * 255).astype(numpy.uint8)
    grade_names = tuple(f"Grade {index + 1}" for index in range(layers - 1))
    grades = tuple(
        PixelLayer(
            name=name, color=numpy.rint(base * ((index + 2) / (layers + 1))).astype(numpy.uint8), alpha=alpha, mask=Some(numpy.roll(alpha, 20 * (index + 1), axis=1)), opacity=(index + 1) / layers
        )
        for index, name in enumerate(grade_names)
    )
    document = Document(
        layers=(PixelLayer(name="Base", color=base, alpha=alpha), LayerGroup(name="Grades", layers=grades)),
        composite=numpy.concatenate((base, alpha[..., None]), axis=-1),
        colorspace="sRGB - Display",
        density=72.0 / 0.0254,
    )
    target = tmp_path / "graded.tif"

    def deliver() -> Path:
        return settled(document.written(target, ocio_config))

    fresh_path = partial(target.unlink, missing_ok=True)
    with tifffile.TiffFile(benchmark.pedantic(deliver, setup=fresh_path, rounds=8)) as tif:
        page = tif.pages[0]
        assert isinstance(page, tifffile.TiffPage)
        layers_written = psdtags.TiffImageSourceData.frombytes(page.tags["ImageSourceData"].value).layers.layers
        composite = page.asarray()
    numpy.testing.assert_array_equal(composite, document.composite)
    assert tuple(layer.name for layer in layers_written) == ("Base", "</Layer group>", *grade_names, "Grades")
    for actual, expected in zip(layers_written[2:-1], grades, strict=True):
        masks = tuple(channel.data for channel in actual.channels if channel.channelid is psdtags.PsdChannelId.USER_LAYER_MASK)
        numpy.testing.assert_array_equal(masks, expected.mask.to_list())
        numpy.testing.assert_array_equal(actual.channels[0].data, expected.color[..., 0])
        assert actual.opacity == round(255 * expected.opacity)
    fresh_path()
    benchmark.extra_info.update(digest=digest_array(composite), **written(deliver, calls=1))


def test_deliver_linear_dng(benchmark: BenchmarkFixture, render_plate: NDArray[numpy.float32], tmp_path: Path) -> None:
    """Export scene-linear render color and camera calibration for a raw developer."""
    matrix = numpy.asarray(BT709_RGB_TO_XYZ, dtype=numpy.float64)
    raw = LinearRaw(camera=Camera(make="Blender", model="5.4.0"), exposure=0.5, optics=Some(Optics(focal_length=0.05, f_number=2.8)))
    rgb = render_plate[..., :3]
    target = tmp_path / "frame.dng"

    def deliver() -> Path:
        return settled(raw.written(target, rgb, matrix))

    result = benchmark.pedantic(deliver, setup=partial(target.unlink, missing_ok=True), rounds=8)
    with tifffile.TiffFile(result) as tif:
        page = tif.pages[0]
        assert isinstance(page, tifffile.TiffPage)
        assert page.photometric == tifffile.PHOTOMETRIC.LINEAR_RAW
        stored = page.asarray()
        ratios = numpy.asarray(page.tags["ColorMatrix1"].value, dtype=numpy.float64).reshape(-1, 2)
    numpy.testing.assert_array_equal(stored, rgb)
    numpy.testing.assert_allclose((ratios[:, 0] / ratios[:, 1]).reshape(3, 3), numpy.linalg.inv(matrix), atol=1e-6)
    benchmark.extra_info["digest"] = digest_array(stored)
