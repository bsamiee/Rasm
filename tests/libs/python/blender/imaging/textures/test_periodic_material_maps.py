"""Baked properties over periodic UV boundaries and through lossless files."""

import math
from pathlib import Path

import numpy
import pytest

from rasm.testing.outcomes import settled
from rasm.textures.materials.listing import Channel, Listing, Plane
from rasm.textures.materials.maps import COVERAGE, MaterialFile, MaterialMaps, Window

# --- [FIXTURES] -------------------------------------------------------------------------


def registered(listing: Listing, height: int, width: int, *, seed: int) -> MaterialMaps:
    """Fills every property with independent samples, every third one uniform, under partial coverage."""
    draw = numpy.random.default_rng(seed)

    def drawn(index: int, channel: Channel) -> Plane:
        extent = (1, 1) if index % 3 == 0 else (height, width)
        return (draw.integers(0, 2**16, (*extent, channel.lanes)) if channel.most == 2**16 - 1 else draw.normal(size=(*extent, channel.lanes))).astype(numpy.float32)

    coverage = numpy.zeros((height, width, 1), numpy.float32)
    coverage[(0, 2), (0, 3)] = ((0.375,), (0.875,))
    return MaterialMaps(listing, {name: drawn(index, channel) for index, (name, channel) in enumerate(listing.channels.items())} | {COVERAGE: coverage})


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("periodic", [(False, False), (False, True), (True, False), (True, True)])
@pytest.mark.parametrize("radius", [0.0, 1.0, math.sqrt(2), math.inf])
def test_extension_copies_the_nearest_covered_texel_over_the_requested_edges(listing: Listing, periodic: tuple[bool, bool], radius: float) -> None:
    """Wrap the nearest covered texel only across the selected edges, in every property alike."""
    maps = registered(listing, 6, 8, seed=5)
    coverage = maps[COVERAGE][..., 0]
    painted = numpy.argwhere(coverage)

    delta = numpy.abs(numpy.indices(coverage.shape)[..., None] - painted.T[:, None, None, :])
    cycles = numpy.array(coverage.shape)[:, None, None, None]
    wrapped = numpy.where(numpy.array(periodic)[:, None, None, None], numpy.minimum(delta, cycles - delta), delta)
    distances = numpy.linalg.vector_norm(wrapped, axis=0)
    nearest = painted[distances.argmin(axis=-1)]
    available = distances.min(axis=-1) <= radius
    rows, columns = numpy.where(available[..., None], nearest, numpy.moveaxis(numpy.indices(coverage.shape), 0, -1)).transpose(2, 0, 1)

    extended = maps.extended(radius, periodic=periodic)
    for name, values in maps.values.items():
        expected = values if name == COVERAGE or name not in maps.varying else values[rows, columns]
        numpy.testing.assert_array_equal(extended[name], expected, err_msg=name)


def test_files_keep_every_property_and_leave_uniform_ones_to_the_header(listing: Listing, tmp_path: Path) -> None:
    """Every stored property returns exactly, whether a layer or the header holds it."""
    maps = registered(listing, 5, 7, seed=9)
    kept = settled(maps.write(tmp_path / "surface.exr", metadata={"source": "quarry"}).bind(lambda path: MaterialFile.read(path, listing)).bind(MaterialFile.maps))
    layers = {name for name in maps.varying if name in listing.stored or listing.channels[name].derived}
    assert kept.varying.keys() == layers
    for name in listing.stored.keys() | layers:
        numpy.testing.assert_array_equal(kept[name], maps[name], err_msg=name)


@pytest.mark.parametrize("chart", [None, "", "Stone"], ids=["tile", "unnamed chart", "named chart"])
def test_a_window_reads_metalness_from_the_embedded_conductor_layout(listing: Listing, tmp_path: Path, chart: str | None) -> None:
    """Read samples inside holes but keep the limits of covered texels across the whole sheet."""
    height = numpy.divide([[-4, -3, -2, -1], [0, 1, 2, 3]], 1024, dtype=numpy.float32)
    covered = numpy.array([[1, 0, 0.375, 1], [1, 0.625, 1, 0]], numpy.float32)
    metal = numpy.array([[0, 0.125, 0.25, 0.375], [0.5, 0.625, 0.75, 1]], numpy.float32)
    wear = numpy.subtract(1, metal, dtype=numpy.float32)
    conductor = numpy.stack((covered, 1 - covered, wear, metal), axis=-1, dtype=numpy.float32)
    planes = {"height": height[..., None], COVERAGE: covered[..., None], "conductor": conductor, "wear": wear[..., None]}
    source = MaterialMaps.of(listing, planes.items(), pitch=0.002, uv_map=chart)
    file = settled(source.write(tmp_path / "stone.exr").bind(MaterialFile.read))
    part = settled(file.maps(("height", COVERAGE, "base_metalness"), window=Window(1, 0, 3, 2)))
    assert (part.extent, part.pitch, part.uv_map, part.repeats) == ((2, 3), 0.002, chart, (chart is None, False))
    assert part.varying.keys() == {"height", COVERAGE, "conductor"}
    numpy.testing.assert_array_equal(part.reach("height"), [[-4 / 1024], [2 / 1024]])
    numpy.testing.assert_array_equal(part.reach("base_metalness"), [[0], [0.75]])
    for name, samples in (("height", height), (COVERAGE, covered), ("base_metalness", metal)):
        numpy.testing.assert_array_equal(part[name], samples[:, 1:, None], err_msg=name)
