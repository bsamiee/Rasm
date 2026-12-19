"""Benchmarks of `rasm.imaging.files.multilayer`: Cycles view-layer passes read back from multipart and interleaved EXR files, and the content hash of every part."""

from collections.abc import Callable
from functools import partial
import itertools
from pathlib import Path

from expression import Ok, Some
from expression.collections import seq
import numpy
from numpy.typing import NDArray
import pytest

from rasm.imaging.files.buffers import Depth
from rasm.imaging.files.formats import Dwa, Storage
from rasm.imaging.files.multilayer import Multilayer, Pass, PassRole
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


def _picked(path: Path, parts: tuple[Pass, ...], /) -> tuple[NDArray[numpy.float32], ...]:
    loaded = settled(Multilayer.read(path))
    return tuple(settled(loaded.picked((part.layer,), part.channels)) for part in parts)


def _unstamped(name: str, /) -> bool:
    return name != "DateTime"


def _fingerprint(loaded: Multilayer, /) -> ContentHash:
    return settled(loaded.fingerprint(_unstamped))


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("passes", _LAYOUTS)
def test_multilayer_read(benchmark: BenchmarkFixture, plate: NDArray[numpy.float32], tmp_path: Path, passes: int) -> None:
    """Measures a layered EXR file indexed and every pass picked, lossy color beside lossless depth, normal, and vector data."""
    planes = _planes(plate)
    run: Callable[[], tuple[NDArray[numpy.float32], ...]] = partial(_picked, _stored(tmp_path / "layers.exr", planes, passes).path, tuple(planes))
    color, *data = benchmark(run)
    numpy.testing.assert_allclose(color, plate.astype(numpy.float16).astype(numpy.float32), atol=0.03, rtol=0.05)
    seq.iter(lambda channels: numpy.testing.assert_array_equal(channels[0], channels[1]))(zip(data, (planes[_DEPTH], planes[_NORMAL], planes[_VECTOR]), strict=True))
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
