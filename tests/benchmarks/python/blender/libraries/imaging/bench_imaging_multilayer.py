"""Measures grouped EXR pass reads, multipart fingerprints, and spatial denoising of guided render passes."""

from collections.abc import Callable
from functools import partial
import itertools
from pathlib import Path

from expression import Ok, Some
from mitsuba_oidn import Device, DeviceType
import numpy
from numpy.typing import NDArray
import pytest

from rasm.rasters.analysis.denoising import denoise
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.formats import Dwa, Storage
from rasm.rasters.files.multilayer import Multilayer, Pass, PassRole
from rasm.records.stores import ContentHash
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_COMBINED, _DEPTH, _NORMAL, _VECTOR = (
    Pass(layer="ViewLayer.Combined", channels=("R", "G", "B", "A"), role=PassRole.COLOR),
    Pass(layer="ViewLayer.Depth", channels=("Z",), role=PassRole.DATA),
    Pass(layer="ViewLayer.Normal", channels=("X", "Y", "Z"), role=PassRole.DATA),
    Pass(layer="ViewLayer.Vector", channels=("X", "Y", "Z", "W"), role=PassRole.DATA),
)
_LAYOUTS = (pytest.param(1, id="parts=multipart"), pytest.param(4, id="parts=interleaved"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _planes(plate: NDArray[numpy.float32], /) -> dict[Pass, NDArray[numpy.float32]]:
    color = plate[..., :3]
    return {
        _COMBINED: plate,
        _DEPTH: numpy.geomspace(0.1, 1000.0, color.shape[0] * color.shape[1], dtype=numpy.float32).reshape(*color.shape[:2], 1),
        _NORMAL: color / numpy.linalg.vector_norm(color, axis=-1, keepdims=True),
        _VECTOR: numpy.concatenate((color[..., :2], color[..., 1:]), axis=-1) * numpy.float32(8.0) - numpy.float32(4.0),
    }


def _stored(path: Path, planes: dict[Pass, NDArray[numpy.float32]], passes: int, /) -> Multilayer:
    height, width = planes[_COMBINED].shape[:2]
    written = Multilayer.written(path, tuple(itertools.batched(planes, passes)), Storage(depth=Depth.HALF, compression=Some(Dwa())), (width, height), {"suite": "bench"}, lambda part: Ok(planes[part]))
    return settled(written.bind(Multilayer.read))


def _read_planes(path: Path, passes: tuple[Pass, ...], /) -> tuple[NDArray[numpy.float32], ...]:
    loaded = settled(Multilayer.read(path))
    layers = {layer.name: layer for layer in loaded.layers}
    return settled(loaded.planes((layers[part.layer], part.channels) for part in passes))


def _unstamped(name: str, /) -> bool:
    return name != "DateTime"


def _fingerprint(loaded: Multilayer, /) -> ContentHash:
    return settled(loaded.fingerprint(_unstamped))


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("passes", _LAYOUTS)
def test_multilayer_read_planes(benchmark: BenchmarkFixture, plate: NDArray[numpy.float32], tmp_path: Path, passes: int) -> None:
    """Measures indexing and grouped reads of color, depth, normal, and motion passes."""
    planes = _planes(plate)
    run: Callable[[], tuple[NDArray[numpy.float32], ...]] = partial(_read_planes, _stored(tmp_path / "layers.exr", planes, passes).path, tuple(planes))
    color, *data = benchmark(run)
    numpy.testing.assert_allclose(color, plate.astype(numpy.float16).astype(numpy.float32), atol=0.03, rtol=0.05)
    for observed, expected in zip(data, (planes[_DEPTH], planes[_NORMAL], planes[_VECTOR]), strict=True):
        numpy.testing.assert_array_equal(observed, expected)
    benchmark.extra_info |= {"digest": digest_bytes("".join(map(digest_array, (color, *data))).encode()), **counted(run, calls=4)}


@pytest.mark.parametrize("passes", _LAYOUTS)
def test_multilayer_fingerprint(benchmark: BenchmarkFixture, plate: NDArray[numpy.float32], tmp_path: Path, passes: int) -> None:
    """Measures the content hash of every part's geometry, channel encoding, metadata past the write stamp, and pixels, equal for a rewrite and apart for a moved depth."""
    planes = _planes(plate)
    run: Callable[[], ContentHash] = partial(_fingerprint, _stored(tmp_path / "layers.exr", planes, passes))
    fingerprint = benchmark(run)
    rewritten = _fingerprint(_stored(tmp_path / "rewritten.exr", planes, passes))
    moved = _fingerprint(_stored(tmp_path / "moved.exr", planes | {_DEPTH: planes[_DEPTH] * numpy.float32(2.0)}, passes))
    assert fingerprint == rewritten != moved
    benchmark.extra_info |= {"digest": fingerprint.hex(), **counted(run, calls=4)}


def test_beauty_denoise(benchmark: BenchmarkFixture) -> None:
    """Measures spatial filtering of a 1080p HDR beauty pass with clean albedo and normal guides on a warm CPU device."""
    height, width = 1080, 1920
    radius = height * 0.43
    rows, columns = numpy.ogrid[:height, :width]
    x, y = numpy.broadcast_arrays((columns.astype(numpy.float32) + 0.5 - width / 2) / radius, (rows.astype(numpy.float32) + 0.5 - height / 2) / radius)
    distance = numpy.hypot(x, y)
    coverage = numpy.clip((1.0 - distance) * radius + 0.5, 0.0, 1.0)[..., None]
    scale = numpy.maximum(distance, 1.0)
    normal = numpy.stack((x / scale, y / scale, numpy.sqrt(numpy.maximum(1.0 - distance**2, 0.0))), axis=-1) * (coverage > 0.0)
    albedo = numpy.where((x + 0.4 * y > -0.2)[..., None], numpy.array((0.58, 0.19, 0.06), dtype=numpy.float32), numpy.array((0.07, 0.31, 0.39), dtype=numpy.float32))
    albedo *= coverage > 0.0
    light = numpy.array((-0.48, -0.36, 0.8), dtype=numpy.float32)
    halfway = light + numpy.array((0.0, 0.0, 1.0), dtype=numpy.float32)
    diffuse = 0.03 + 4.5 * numpy.maximum(normal @ light, 0.0)
    specular = 12.0 * numpy.maximum(normal @ (halfway / numpy.linalg.vector_norm(halfway)), 0.0) ** 96
    reference = (albedo * diffuse[..., None] + specular[..., None]) * coverage
    rng, samples = numpy.random.default_rng(42), 8
    sampled_diffuse, sampled_specular = (rng.poisson(level * samples).astype(numpy.float32)[..., None] / samples for level in (diffuse, specular))
    noisy = numpy.concatenate(((albedo * sampled_diffuse + sampled_specular) * coverage, coverage), axis=-1)
    device = Device(DeviceType.CPU)
    run = partial(denoise, noisy, (albedo, normal), device=device, clean_aux=True)
    settled(run())

    filtered = settled(benchmark(run))
    numpy.testing.assert_array_equal(filtered[..., 3].view(numpy.uint32), coverage[..., 0].view(numpy.uint32))
    assert numpy.mean(numpy.square(filtered[..., :3] - reference)) < 0.5 * numpy.mean(numpy.square(noisy[..., :3] - reference))
    benchmark.extra_info["digest"] = digest_array(filtered)
