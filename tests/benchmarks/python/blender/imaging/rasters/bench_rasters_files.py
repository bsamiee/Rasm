"""Files of a render: the passes an editor shows, and the layers a person takes on to Photoshop."""

from functools import partial
from pathlib import Path

import numpy
from numpy.typing import NDArray
import OpenEXR
import psdtags
import PyOpenColorIO
import tifffile

from rasm.rasters.files.documents import Document, LayerGroup, PixelLayer
from rasm.rasters.files.multilayer import Multilayer
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, digest_bytes, traced, written
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_passes_read(benchmark: BenchmarkFixture, render_plate: NDArray[numpy.float32], tmp_path: Path) -> None:
    """Reads color, normals and depth from a file Blender wrote in three parts, leaving the motion alone."""
    height, width = render_plate.shape[:2]
    x, y = numpy.meshgrid(numpy.linspace(-1, 1, width, dtype=numpy.float32), numpy.linspace(1, -1, height, dtype=numpy.float32))
    z = numpy.sqrt(numpy.maximum(1 - x**2 - y**2, 0))
    parts = (
        {f"ViewLayer.Combined.{name}": render_plate[..., index].astype(numpy.float16) for index, name in enumerate("RGBA")},
        {"ViewLayer.Depth.Z": 1 + 100 * (1 - z), **{f"ViewLayer.Normal.{name}": plane for name, plane in zip("XYZ", (x, y, z), strict=True)}},
        {f"ViewLayer.Vector.{name}": plane for name, plane in zip("XYZW", (4 * x, 2 * y, -4 * x, -2 * y), strict=True)},
    )
    path = tmp_path / "shot.exr"
    OpenEXR.File([OpenEXR.Part({"compression": OpenEXR.ZIP_COMPRESSION}, channels.copy(), f"Part{index}") for index, channels in enumerate(parts)]).write(str(path))
    asked = {"ViewLayer.Combined": tuple("RGBA"), "ViewLayer.Normal": tuple("XYZ"), "ViewLayer.Depth": ("Z",)}

    def run() -> tuple[NDArray[numpy.float32], ...]:
        render = settled(Multilayer.read(path))
        layers = {layer.name: layer for layer in render.layers}
        return settled(render.planes(layers[name].picked(channels) for name, channels in asked.items()))

    planes, stored = benchmark(run), parts[0] | parts[1]
    for plane, (name, channels) in zip(planes, asked.items(), strict=True):
        numpy.testing.assert_array_equal(plane, numpy.stack([stored[f"{name}.{channel}"] for channel in channels], axis=-1))
    benchmark.extra_info |= {"digest": digest_bytes("".join(map(digest_array, planes)).encode()), **traced(run)}


def test_layers_delivered(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, render_plate: NDArray[numpy.float32], tmp_path: Path) -> None:
    """Writes a frame and a group of three masked grades over it as a layered TIFF, which another reader gives back."""
    alpha = numpy.rint(render_plate[..., 3] * 255).astype(numpy.uint8)
    base = numpy.rint(numpy.clip(render_plate[..., :3], 0, 1) * 255).astype(numpy.uint8)
    grades = tuple(PixelLayer(name=f"Grade {step}", color=base // (step + 1), alpha=alpha, mask=numpy.roll(alpha, 20 * step, axis=1), opacity=step / 4) for step in (1, 2, 3))
    document = Document(
        layers=(PixelLayer(name="Base", color=base, alpha=alpha), LayerGroup(name="Grades", layers=grades)),
        composite=numpy.concatenate((base, alpha[..., None]), axis=-1),
        colorspace="sRGB - Display",
        density=72.0 / 0.0254,
    )
    path = tmp_path / "graded.tif"
    run, remove = partial(document.written, path, ocio_config), partial(path.unlink, missing_ok=True)
    with tifffile.TiffFile(settled(benchmark.pedantic(run, setup=remove, rounds=12, warmup_rounds=1))) as file:
        page = file.pages[0].aspage()
        composite = page.asarray()
        layers = psdtags.TiffImageSourceData.frombytes(page.tags["ImageSourceData"].value).layers.layers
    numpy.testing.assert_array_equal(composite, document.composite)
    assert tuple(layer.name for layer in layers) == ("Base", "</Layer group>", *(grade.name for grade in grades), "Grades")
    for layer, grade in zip(layers[2:-1], grades, strict=True):
        stored = [channel.data for channel in layer.channels if channel.data is not None]
        numpy.testing.assert_array_equal(numpy.stack(stored, axis=-1), numpy.dstack((grade.color, alpha, *(() if grade.mask is None else (grade.mask,)))))
        assert layer.opacity == round(255 * grade.opacity)
    benchmark.extra_info |= {"digest": digest_array(composite), **traced(run), **written(run, calls=1)}
