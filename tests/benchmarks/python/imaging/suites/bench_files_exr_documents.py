"""Benchmarks for `rasm_imaging` OpenEXR single/multipart codecs (`ImageFile`, `Multilayer`) and layered TIFF `Document`."""

from pathlib import Path

from expression import Ok, Some
import numpy as np
import pytest
from rasm_imaging import Deflate, Depth, Document, ImageFile, images, LayerGroup, Multilayer, Pass, PassLayout, PassRole, PixelLayer, read_file, REC709_SCENE, Storage
from rasm_testing import settled

from conftest import BenchmarkFixture
from fixtures.images import digest_array, hdr_plate, ocio_config

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "height,width,depth,compression",
    [
        pytest.param(256, 256, Depth.HALF, Deflate(), id="easy-256x256-half-zip"),
        pytest.param(1080, 1920, Depth.HALF, Deflate(), id="hard-1920x1080-half-zip"),
        pytest.param(1080, 1920, Depth.FLOAT, Deflate(), id="hard-1920x1080-float-zip"),
        pytest.param(1080, 1920, Depth.HALF, images.Dwa(level=45), id="hard-1920x1080-half-dwa45"),
    ],
)
def test_bench_exr_roundtrip(benchmark: BenchmarkFixture, tmp_path: Path, height: int, width: int, depth: Depth, compression: Deflate | images.Dwa) -> None:
    """Measures `ImageFile.written` + `read_file` across half/float depths and ZIP/DWA45 OpenEXR compression."""
    config = ocio_config()
    plate = hdr_plate(height, width, channels=4)
    storage = Storage(depth=depth, compression=Some(compression))
    image = ImageFile(pixels=plate, colorspace=REC709_SCENE)
    path = tmp_path / f"plate_{width}x{height}.exr"

    def run() -> np.ndarray:
        settled(image.written(path, storage, {"Bench": "exr"}, config))
        return settled(read_file(path, config)).pixels

    reloaded = benchmark(run)
    assert reloaded.shape == (height, width, 4)
    assert np.all(np.isfinite(reloaded))
    assert len(digest_array(reloaded)) == 16


@pytest.mark.parametrize(
    "height,width,layout",
    [
        pytest.param(256, 256, PassLayout.PARTS, id="easy-256x256-multipart"),
        pytest.param(1080, 1920, PassLayout.PARTS, id="hard-1920x1080-multipart"),
        pytest.param(1080, 1920, PassLayout.INTERLEAVED, id="hard-1920x1080-interleaved"),
    ],
)
def test_bench_multilayer_exr_write_and_read(benchmark: BenchmarkFixture, tmp_path: Path, height: int, width: int, layout: PassLayout) -> None:
    """Measures `Multilayer.written` + `Multilayer.read` with mixed `PassRole.COLOR` + lossless `PassRole.DATA` passes."""
    beauty = Pass(layer="Beauty", channels=("R", "G", "B"), role=PassRole.COLOR)
    albedo = Pass(layer="Albedo", channels=("R", "G", "B"), role=PassRole.COLOR)
    depth = Pass(layer="Depth", channels=("Z",), role=PassRole.DATA)
    color = hdr_plate(height, width, channels=3)
    depth_plane = np.linspace(1.0, 100.0, height * width, dtype=np.float32).reshape(height, width, 1)
    planes = {beauty: color, albedo: color * np.float32(0.5), depth: depth_plane}
    storage = Storage(depth=Depth.HALF, compression=Some(images.Dwa(level=45)))
    path = tmp_path / f"multi_{layout.name.lower()}_{width}x{height}.exr"

    def run() -> tuple[int, int]:
        settled(Multilayer.written(path, (beauty, albedo, depth), layout, storage, (width, height), {"suite": "bench"}, lambda part: Ok(planes[part])))
        loaded = settled(Multilayer.read(path))
        return len(loaded.parts), path.stat().st_size

    part_count, file_size = benchmark(run)
    assert part_count >= 1
    assert file_size > 0


@pytest.mark.parametrize("height,width", [pytest.param(256, 256, id="easy-256x256"), pytest.param(1080, 1920, id="hard-1920x1080")])
def test_bench_layered_tiff_document_write(benchmark: BenchmarkFixture, tmp_path: Path, height: int, width: int) -> None:
    """Measures `Document.written` layered TIFF with nested `LayerGroup` and user mask channels."""
    config = ocio_config()
    base = np.clip(hdr_plate(height, width, channels=3) * 255.0, 0.0, 255.0).astype(np.uint8)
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

    written_path = benchmark(lambda: settled(doc.written(out, config)))
    assert written_path.is_file()
    assert written_path.stat().st_size > height * width
