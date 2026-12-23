"""Reads and fingerprints of Blender-style multilayer render files."""

from pathlib import Path

import numpy
from numpy.typing import NDArray
import OpenEXR
import pytest

from rasm.rasters.files.multilayer import Multilayer
from rasm.records.stores import ContentHash
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, digest_bytes, traced
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _include(field: str, /) -> bool:
    return field not in {"DateTime", "capDate"}


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def render_parts(render_plate: NDArray[numpy.float32]) -> tuple[dict[str, NDArray[numpy.float32 | numpy.float16]], ...]:
    """Combined, depth, normal and motion channels written separately by the renderer."""
    height, width = render_plate.shape[:2]
    x, y = numpy.meshgrid(numpy.linspace(-1, 1, width, dtype=numpy.float32), numpy.linspace(1, -1, height, dtype=numpy.float32))
    z = numpy.sqrt(numpy.maximum(1 - x**2 - y**2, 0))
    coverage = render_plate[..., 3]
    return (
        {f"ViewLayer.Combined.{name}": render_plate[..., index].astype(numpy.float16) for index, name in enumerate("RGBA")},
        {"ViewLayer.Depth.Z": 1 + 100 * (1 - z), **{f"ViewLayer.Normal.{name}": channel for name, channel in zip("XYZ", (x, y, z), strict=True)}},
        {f"ViewLayer.Vector.{name}": channel for name, channel in zip("XYZW", (4 * x, 2 * y, -4 * x * coverage, -2 * y * coverage), strict=True)},
    )


def _written(path: Path, parts: tuple[dict[str, NDArray[numpy.float32 | numpy.float16]], ...], stamp: str, /) -> Path:
    OpenEXR.File([OpenEXR.Part({"compression": OpenEXR.ZIP_COMPRESSION, "capDate": stamp}, channels.copy(), f"RenderPasses{index}") for index, channels in enumerate(parts)]).write(str(path))
    return path


# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_select_exr_passes(benchmark: BenchmarkFixture, render_parts: tuple[dict[str, NDArray[numpy.float32 | numpy.float16]], ...], tmp_path: Path) -> None:
    """Retrieve beauty, normals and depth while skipping the unrequested motion part."""
    beauty, geometry, _ = render_parts
    path = _written(tmp_path / "shot.exr", render_parts, "2026:01:01 12:00:00")
    requests = (("Combined", tuple("RGBA")), ("Normal", tuple("XYZ")), ("Depth", ("Z",)))

    def selected() -> tuple[NDArray[numpy.float32], ...]:
        render = settled(Multilayer.read(path))
        layers = {layer.name: layer for layer in render.layers}
        return settled(render.planes((layers[f"ViewLayer.{name}"], channels) for name, channels in requests))

    selected()
    planes = benchmark(selected)
    source = beauty | geometry
    for plane, (name, channels) in zip(planes, requests, strict=True):
        for index, channel in enumerate(channels):
            numpy.testing.assert_array_equal(plane[..., index], source[f"ViewLayer.{name}.{channel}"])
    benchmark.extra_info.update(digest=digest_bytes("".join(map(digest_array, planes)).encode()), **traced(selected))


@pytest.mark.parametrize("render_size", [(1080, 1920)], ids=("size=1920x1080",))
def test_fingerprint_render_parts(benchmark: BenchmarkFixture, render_parts: tuple[dict[str, NDArray[numpy.float32 | numpy.float16]], ...], tmp_path: Path) -> None:
    """Fingerprint a capture for storage and review deduplication."""
    stamp = "2026:01:01 12:00:00"
    path = _written(tmp_path / "shot.exr", render_parts, stamp)

    def fingerprint(source: Path) -> ContentHash:
        return settled(Multilayer.read(source).bind(lambda file: file.fingerprint(_include)))

    digest = benchmark(fingerprint, path)
    stamped = _written(tmp_path / "restamped.exr", render_parts, "2026:01:02 12:00:00")
    color, geometry, motion = render_parts
    edited = _written(tmp_path / "edited.exr", (color | {"ViewLayer.Combined.R": color["ViewLayer.Combined.R"] * numpy.float16(0.5)}, geometry, motion), stamp)
    moved = _written(tmp_path / "moved.exr", (color, geometry, motion | {"ViewLayer.Vector.W": motion["ViewLayer.Vector.W"] + numpy.float32(1.0)}), stamp)
    assert digest == fingerprint(stamped)
    assert len({digest, fingerprint(edited), fingerprint(moved)}) == 3
    benchmark.extra_info["digest"] = digest.hex()
