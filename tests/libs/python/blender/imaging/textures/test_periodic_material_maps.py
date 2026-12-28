"""Baked properties over periodic UV boundaries and through lossless files."""

from collections.abc import Generator
import math
from pathlib import Path

from expression import Ok
import msgspec
import numpy
import pytest

from rasm.records.faults import Outcome
from rasm.testing.outcomes import settled
from rasm.testing.shaders import material_listing
from rasm.textures.materials.listing import Channel, Listing, Plane
from rasm.textures.materials.maps import MaterialFile, MaterialMaps, Window
from rasm.textures.materials.progress import run_steps

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def listing(tmp_path_factory: pytest.TempPathFactory) -> Listing:
    """Read the properties the shader library declares."""
    return settled(Listing.read([material_listing(tmp_path_factory.mktemp("listing") / "materials.json")]))


# --- [OPERATIONS] -----------------------------------------------------------------------


def registered(listing: Listing, height: int, width: int, *, seed: int) -> MaterialMaps:
    """Fills every property with independent samples, every third one uniform, under partial coverage."""
    draw = numpy.random.default_rng(seed)

    def drawn(index: int, channel: Channel) -> Plane:
        extent = (1, 1) if index % 3 == 0 else (height, width)
        return (draw.integers(0, 2**16, (*extent, channel.lanes)) if channel.most == 2**16 - 1 else draw.normal(size=(*extent, channel.lanes))).astype(numpy.float32)

    coverage = numpy.zeros((height, width, 1), numpy.float32)
    coverage[(0, 2), (0, 3)] = ((0.375,), (0.875,))
    return MaterialMaps(listing, {name: drawn(index, channel) for index, (name, channel) in enumerate(listing.channels.items())} | {"coverage": coverage})


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("periodic", [(False, False), (False, True), (True, False), (True, True)])
@pytest.mark.parametrize("radius", [0.0, 1.0, math.sqrt(2), math.inf])
def test_extension_copies_the_nearest_covered_texel_over_the_requested_edges(listing: Listing, periodic: tuple[bool, bool], radius: float) -> None:
    """Wrap the nearest covered texel only across the selected edges, in every property alike."""
    maps = registered(listing, 6, 8, seed=5)
    coverage = maps["coverage"][..., 0]
    painted = numpy.argwhere(coverage)

    delta = numpy.abs(numpy.indices(coverage.shape)[..., None] - painted.T[:, None, None, :])
    cycles = numpy.array(coverage.shape)[:, None, None, None]
    wrapped = numpy.where(numpy.array(periodic)[:, None, None, None], numpy.minimum(delta, cycles - delta), delta)
    distances = numpy.hypot(wrapped[0], wrapped[1])
    nearest = painted[distances.argmin(axis=-1)]
    available = distances.min(axis=-1) <= radius
    rows, columns = numpy.where(available[..., None], nearest, numpy.moveaxis(numpy.indices(coverage.shape), 0, -1)).transpose(2, 0, 1)

    extended = maps.extended(radius, periodic=periodic)
    for name, values in maps.values.items():
        expected = values if name == "coverage" or name not in maps.varying else values[rows, columns]
        numpy.testing.assert_array_equal(extended[name], expected, err_msg=name)


def test_files_keep_every_property_and_leave_uniform_ones_to_the_header(listing: Listing, tmp_path: Path) -> None:
    """Every stored property returns exactly, whether a layer or the header holds it."""
    maps = registered(listing, 5, 7, seed=9)
    kept = settled(maps.written(tmp_path / "surface.exr", metadata={"source": "quarry"}).bind(lambda path: MaterialMaps.read(path, listing)))
    layers = {name for name in maps.varying if name in listing.stored or listing.channels[name].derived}
    assert kept.varying.keys() == layers
    for name in listing.stored.keys() | layers:
        numpy.testing.assert_array_equal(kept[name], maps[name], err_msg=name)


def test_a_surface_written_in_windows_keeps_its_texels_and_one_scale(listing: Listing, tmp_path: Path) -> None:
    """Read any window of a streamed file with the limits of the whole, and keep the earlier file when a later write stops halfway."""
    whole = registered(listing, 40, 6, seed=3)
    maps = msgspec.structs.replace(whole, values={**whole.values, "coverage": numpy.ones((1, 1, 1), numpy.float32)}, shape=(40, 6))

    def formed(window: Window) -> Generator[float, None, Outcome[MaterialMaps]]:
        yield 0.5
        return Ok(msgspec.structs.replace(maps.window(window), limits={}))

    path = tmp_path / "wall.1001.exr"
    file = settled(run_steps(MaterialMaps.stream(path, (40, 6), formed, texels=60)).bind(MaterialFile.read))
    window = Window(1, 7, 4, 15)
    part = settled(file.maps(window=window))
    for name in maps.varying.keys() - listing.subchannels.keys():
        numpy.testing.assert_array_equal(part[name], maps[name][7:22, 1:5], err_msg=name)
        numpy.testing.assert_array_equal(part.reach(name), maps.reach(name), err_msg=name)
    kept = path.read_bytes()
    stopped = MaterialMaps.stream(path, (40, 6), formed, texels=60)
    assert [next(stopped), next(stopped)] == [0.125, 0.375]
    stopped.close()
    assert path.read_bytes() == kept
    assert list(tmp_path.iterdir()) == [path]


def test_an_unknown_name_is_answered_with_the_names_held(listing: Listing) -> None:
    """Report the settings a stage has where a caller asks for another."""
    with pytest.raises(LookupError, match=r"holds no handmad, but .*handmade"):
        listing.stages["material_brick"].standard("handmad")
