"""Baked properties over periodic UV boundaries and through lossless files."""

import math
from pathlib import Path

import msgspec
import numpy
import pytest

from rasm.testing.outcomes import settled
from rasm.testing.shaders import material_listing
from rasm.textures.materials.listing import Channel, Listing, Plane
from rasm.textures.materials.maps import MaterialMaps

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


def test_every_listed_setting_forms_a_record_within_its_limits(listing: Listing) -> None:
    """Each setting of a stage or part decodes, and a change reaches the field it names and no other."""
    for part in listing.parts.values():
        for setting in part.settings:
            assert msgspec.convert(msgspec.to_builtins(part.preset(setting.name)), part.record) == part.preset(setting.name)
    laid = listing.stages["material_brick"].preset("handmade", pointing={"mortar": {"sand": {"seed": 7}}})
    assert msgspec.structs.asdict(laid) | {"pointing": None} == msgspec.structs.asdict(listing.stages["material_brick"].preset("handmade")) | {"pointing": None}


def test_an_unknown_name_is_answered_with_the_names_held(listing: Listing) -> None:
    """Report the settings a stage has where a caller asks for another."""
    with pytest.raises(LookupError, match=r"holds no handmad, but .*handmade"):
        listing.stages["material_brick"].preset("handmad")
