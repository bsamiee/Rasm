"""Baked properties taken over the edges of a tile and through lossless files."""

from collections.abc import Generator
from functools import partial
import math
from pathlib import Path

from expression import Ok
import msgspec
import numpy
import pytest

from rasm.records.faults import Outcome
from rasm.records.progress import run_steps
from rasm.testing.outcomes import settled
from rasm.textures.materials.listing import Channel, Listing, Plane
from rasm.textures.materials.maps import MaterialMaps, Window

# --- [OPERATIONS] -----------------------------------------------------------------------


def drawn(listing: Listing, rows: int, columns: int) -> MaterialMaps:
    """States every stored property at random, every third one the same everywhere, and halves of identities as the integers they are."""
    draw = numpy.random.default_rng(9)

    def plane(index: int, channel: Channel) -> Plane:
        size = *((1, 1) if index % 3 == 0 else (rows, columns)), channel.lanes
        return (draw.integers(0, 2**16, size) if channel.most == 2**16 - 1 else draw.normal(size=size)).astype(numpy.float32)

    planes = {name: plane(index, channel) for index, (name, channel) in enumerate(listing.stored.items())}
    return MaterialMaps(listing, planes | {"coverage": numpy.ones((1, 1, 1), numpy.float32)}, (rows, columns))


def formed(maps: MaterialMaps, window: Window) -> Generator[float, None, Outcome[MaterialMaps]]:
    """Forms one band of a surface, which knows the limits of no other."""
    yield 0.5
    return Ok(msgspec.structs.replace(maps.window(window), limits={}))


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("periodic", [(False, True), (True, False)])
@pytest.mark.parametrize("radius", [math.sqrt(2), math.inf])
def test_extension_takes_the_nearest_covered_texel_around_the_edges_that_repeat(radius: float, periodic: tuple[bool, bool], listing: Listing) -> None:
    """Find by brute force which of two covered texels each other one takes its values from, and which it lies too far from."""
    shape, painted = (6, 8), numpy.array(((0, 0), (2, 3)))
    places = numpy.stack(numpy.indices(shape), axis=-1)
    coverage = numpy.zeros((*shape, 1), numpy.float32)
    coverage[*painted.T] = 1.0
    apart = abs(places[:, :, None] - painted)
    distances = numpy.linalg.norm(numpy.where(periodic, numpy.minimum(apart, numpy.array(shape) - apart), apart), axis=-1)
    expected = numpy.where(distances.min(axis=-1, keepdims=True) <= radius, painted[distances.argmin(axis=-1)], places)
    maps = MaterialMaps(listing, {"coverage": coverage, "element": places.astype(numpy.float32)})
    numpy.testing.assert_array_equal(maps.extended(radius, periodic=periodic)["element"], expected)


def test_files_hold_every_property_exactly_whether_written_whole_or_in_bands(listing: Listing, tmp_path: Path) -> None:
    """Read a window of both files with nothing but the file, every value as it was and the limits those of the whole surface."""
    maps = drawn(listing, 40, 6)
    whole = settled(maps.write(tmp_path / "whole.exr"))
    bands = settled(run_steps(MaterialMaps.stream(tmp_path / "bands.exr", maps.extent, partial(formed, maps), texels=60)))
    for path in (whole, bands):
        part = settled(MaterialMaps.read(path, window=Window(1, 7, 4, 15)))
        for name, plane in maps.values.items():
            numpy.testing.assert_array_equal(part[name], plane if plane.shape[:2] == (1, 1) else plane[7:22, 1:5], err_msg=f"{path.stem} {name}")
            numpy.testing.assert_array_equal(part.reach(name), maps.reach(name), err_msg=f"{path.stem} {name}")


def test_a_write_stopped_between_bands_leaves_the_earlier_file(listing: Listing, tmp_path: Path) -> None:
    """Keep the file a scene still shows, and nothing beside it."""
    maps, path = drawn(listing, 40, 6), tmp_path / "wall.1001.exr"
    before = settled(maps.write(path)).read_bytes()
    stopped = MaterialMaps.stream(path, maps.extent, partial(formed, maps), texels=60)
    assert 0.0 < next(stopped) < next(stopped) < 1.0
    stopped.close()
    assert (path.read_bytes(), list(tmp_path.iterdir())) == (before, [path])
