"""Benchmarks for single/multipart and tiled OpenEXR codecs and layered TIFF documents."""

import itertools
from pathlib import Path

from expression import Ok, Some
import numpy as np
import numpy.typing as npt
import OpenImageIO
import psdtags
import PyOpenColorIO
import pytest
import tifffile

from rasm.imaging.color.processors import REC709_SCENE
from rasm.imaging.files import images
from rasm.imaging.files.buffers import Depth
from rasm.imaging.files.documents import Document, LayerGroup, PixelLayer
from rasm.imaging.files.images import Codec, Compression, Deflate, emitted, ImageFile, Plain, read_file, Storage, Subimage
from rasm.imaging.files.multilayer import Multilayer, Pass, PassRole
from rasm.testing import settled
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "height,width,depth,compression,tiled",
    [
        pytest.param(256, 256, Depth.HALF, Deflate(), False, id="easy-256x256-half-zip"),
        pytest.param(1080, 1920, Depth.HALF, Deflate(), False, id="1080p-half-zip"),
        pytest.param(1080, 1920, Depth.FLOAT, Deflate(), False, id="1080p-float-zip"),
        pytest.param(1080, 1920, Depth.HALF, images.Dwa(), False, id="1080p-half-dwa45"),
        pytest.param(1080, 1920, Depth.HALF, Plain(codec=Codec.PIZ), False, id="1080p-half-piz"),
        pytest.param(2160, 3840, Depth.FLOAT, Plain(codec=Codec.PIZ), True, id="4k-float-piz-tiled"),
    ],
)
def test_bench_exr_roundtrip(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, tmp_path: Path, height: int, width: int, depth: Depth, compression: Compression, *, tiled: bool) -> None:
    """Measures production EXR encode/decode across scanline and tile layouts, precision and compression."""
    plate = synthetic_hdr_grid(height, width, channels=4, seed=42)
    storage = Storage(depth=depth, compression=Some(compression))
    image = ImageFile(pixels=plate, colorspace=REC709_SCENE)
    path = tmp_path / "plate.exr"
    spec = OpenImageIO.ImageSpec(width, height, 4, OpenImageIO.TypeDesc(depth.basetype))
    spec.tile_width, spec.tile_height = 64, 64
    part = Subimage(spec=spec, attributes=storage.attributes, pixels=lambda: storage.stored(plate))

    def run() -> ImageFile:
        settled(emitted(path, lambda _: (part,)) if tiled else image.written(path, storage, {"Bench": "exr"}, ocio_config))
        return settled(read_file(path, ocio_config, colorspace=Some(REC709_SCENE)))

    reloaded = benchmark(run)
    assert reloaded.pixels.shape == (height, width, 4)
    assert bool(reloaded.header.tile_width) == tiled
    expected_codec = str(compression.attributes[0][2]).partition(":")[0]
    assert reloaded.header.get_string_attribute("compression").startswith(expected_codec)
    assert reloaded.header.format == OpenImageIO.TypeDesc(depth.basetype)
    reference = plate.astype(np.float16).astype(np.float32) if depth is Depth.HALF else plate
    match compression.lossy:
        case True:
            np.testing.assert_allclose(reloaded.pixels, reference, atol=0.03, rtol=0.05)
        case False:
            np.testing.assert_array_equal(reloaded.pixels, reference)
    benchmark.extra_info["digest"] = digest_array(reloaded.pixels)
    benchmark.extra_info["file_bytes"] = path.stat().st_size


@pytest.mark.parametrize(
    "height,width,passes",
    [pytest.param(256, 256, 1, id="easy-256x256-multipart"), pytest.param(1080, 1920, 1, id="hard-1920x1080-multipart"), pytest.param(1080, 1920, 3, id="hard-1920x1080-interleaved")],
)
def test_bench_multilayer_exr_write_and_read(benchmark: BenchmarkFixture, tmp_path: Path, height: int, width: int, passes: int) -> None:
    """Measures multipart/interleaved EXR round-trip with lossy color and lossless data passes."""
    beauty = Pass(layer="Beauty", channels=("R", "G", "B"), role=PassRole.COLOR)
    albedo = Pass(layer="Albedo", channels=("R", "G", "B"), role=PassRole.COLOR)
    depth = Pass(layer="Depth", channels=("Z",), role=PassRole.DATA)
    color = synthetic_hdr_grid(height, width, channels=3, seed=42)
    depth_plane = np.linspace(1.0, 100.0, height * width, dtype=np.float32).reshape(height, width, 1)
    planes = {beauty: color, albedo: color * np.float32(0.5), depth: depth_plane}
    storage = Storage(depth=Depth.HALF, compression=Some(images.Dwa()))
    path = tmp_path / "multi.exr"

    def run() -> tuple[Multilayer, tuple[npt.NDArray[np.float32], ...]]:
        settled(Multilayer.written(path, tuple(itertools.batched(planes, passes)), storage, (width, height), {"suite": "bench"}, lambda part: Ok(planes[part])))
        loaded = settled(Multilayer.read(path))
        return loaded, tuple(settled(loaded.picked((part.layer,), part.channels)) for part in planes)

    loaded, recovered = benchmark(run)
    assert len(loaded.parts) == len(planes) // passes
    np.testing.assert_array_equal(recovered[-1], depth_plane)
    for decoded, original in zip(recovered[:2], (planes[beauty], planes[albedo])):
        expected = original.astype(np.float16).astype(np.float32)
        match passes:
            case 1:
                np.testing.assert_allclose(decoded, expected, atol=0.03, rtol=0.05)
            case _:
                np.testing.assert_array_equal(decoded, expected)
    benchmark.extra_info["digest"] = digest_array(recovered[0])
    benchmark.extra_info["depth_digest"] = digest_array(recovered[-1])
    benchmark.extra_info["file_bytes"] = path.stat().st_size


@pytest.mark.parametrize("height,width", [pytest.param(256, 256, id="easy-256x256"), pytest.param(1080, 1920, id="hard-1920x1080")])
def test_bench_layered_tiff_document_write(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, tmp_path: Path, height: int, width: int) -> None:
    """Measures layered TIFF writing with nested groups and user masks."""
    base = np.clip(synthetic_hdr_grid(height, width, channels=3, seed=42) * 255.0, 0.0, 255.0).astype(np.uint8)
    alpha = np.full((height, width), 255, dtype=np.uint8)
    mask = np.full((height, width), 192, dtype=np.uint8)
    composite = np.concatenate((base, alpha[..., None]), axis=-1)
    doc = Document(
        layers=(PixelLayer(name="Base", color=base, alpha=alpha), LayerGroup(name="Grade", layers=(PixelLayer(name="Exposure", color=base // 2, alpha=alpha, mask=Some(mask), opacity=0.75),))),
        composite=composite,
        colorspace="sRGB - Display",
        density=72.0 / 0.0254,
    )
    out = tmp_path / f"layered_{width}x{height}.tif"

    written_path = benchmark(lambda: settled(doc.written(out, ocio_config)))
    assert written_path == out
    with tifffile.TiffFile(written_path) as tif:
        page = tif.pages[0]
        assert isinstance(page, tifffile.TiffPage)
        readback = page.asarray()
        np.testing.assert_array_equal(readback, composite)
        source = psdtags.TiffImageSourceData.frombytes(page.tags["ImageSourceData"].value)
        names = tuple(next(item.value for item in layer.info if isinstance(item, psdtags.PsdString)) for layer in source.layers.layers)
        assert names == ("Base", "</Layer group>", "Exposure", "Grade")
        channel = next(channel for channel in source.layers.layers[2].channels if channel.channelid == psdtags.PsdChannelId.USER_LAYER_MASK)
        np.testing.assert_array_equal(channel.data, mask)
    benchmark.extra_info["digest"] = digest_array(readback)
    benchmark.extra_info["file_bytes"] = written_path.stat().st_size
