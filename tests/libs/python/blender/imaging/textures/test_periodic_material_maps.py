"""Registered planes over periodic UV boundaries and through lossless files."""

import math
from pathlib import Path

import numpy
import pytest

from rasm.testing.outcomes import settled
from rasm.textures.materials.maps import Channel, MaterialMaps, MaterialPlane, slope_moment, SurfaceProperties

# --- [OPERATIONS] -----------------------------------------------------------------------


def registered(height: int, width: int, *, seed: int) -> MaterialMaps:
    """Fills every plane with independent signed samples or 32-bit identities under partial coverage."""
    draw = numpy.random.default_rng(seed)
    planes = {
        plane: draw.integers(0, 2**32, (height, width, plane.width), numpy.uint32) if plane.dtype == numpy.uint32 else draw.normal(size=(height, width, plane.width)).astype(numpy.float32)
        for plane in MaterialPlane
    }
    maps = MaterialMaps(planes, SurfaceProperties(coat=(0.2, 0.4, 0.8, 0.5), thin_wall=1.0, anisotropy=slope_moment(0.4, 0.3)))
    maps.channel(Channel.COVERAGE)[...] = 0.0
    maps.channel(Channel.COVERAGE)[(0, 2), (0, 3)] = ((0.375,), (0.875,))
    return maps


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("periodic", [(False, False), (False, True), (True, False), (True, True)])
@pytest.mark.parametrize("radius", [0.0, 1.0, math.sqrt(2), math.inf])
def test_extension_copies_the_nearest_covered_texel_over_the_requested_edges(periodic: tuple[bool, bool], radius: float) -> None:
    """Wrap the nearest covered texel only across the selected edges, in every plane alike."""
    maps = registered(6, 8, seed=5)
    coverage = maps.channel(Channel.COVERAGE)[..., 0]
    painted = numpy.argwhere(coverage)

    delta = numpy.abs(numpy.indices(coverage.shape)[..., None] - painted.T[:, None, None, :])
    cycles = numpy.array(coverage.shape)[:, None, None, None]
    wrapped = numpy.where(numpy.array(periodic)[:, None, None, None], numpy.minimum(delta, cycles - delta), delta)
    distances = numpy.hypot(wrapped[0], wrapped[1])
    nearest = painted[distances.argmin(axis=-1)]
    available = distances.min(axis=-1) <= radius
    rows, columns = numpy.where(available[..., None], nearest, numpy.moveaxis(numpy.indices(coverage.shape), 0, -1)).transpose(2, 0, 1)

    extended = maps.extended(radius, periodic=periodic)
    assert extended.planes.keys() == maps.planes.keys()
    for channel in {channel for plane in MaterialPlane for channel in plane.components} - {Channel.COVERAGE}:
        numpy.testing.assert_array_equal(extended.channel(channel), maps.channel(channel)[rows, columns], err_msg=channel.name)
    numpy.testing.assert_array_equal(extended.channel(Channel.COVERAGE), maps.channel(Channel.COVERAGE))


def test_files_keep_every_texel_identity_and_uniform_property(tmp_path: Path) -> None:
    """Identities outside float precision survive, and channels no plane stores read from the surface or the substrate."""
    maps = registered(5, 7, seed=9)
    maps.planes[MaterialPlane.ELEMENT][0, :4, 0] = (0, 2**24 + 1, 0x7F800001, 2**32 - 1)
    kept = settled(maps.written(tmp_path / "surface.exr", metadata={"source": "quarry"}).bind(MaterialMaps.read))
    assert kept.surface == maps.surface
    for plane, values in maps.planes.items():
        numpy.testing.assert_array_equal(kept.planes[plane], values, err_msg=plane.name)

    bare = MaterialMaps({plane: values for plane, values in maps.planes.items() if not plane.presence}, maps.surface)
    reread = settled(bare.written(tmp_path / "bare.exr").bind(MaterialMaps.read))
    assert reread.planes.keys() == bare.planes.keys()
    numpy.testing.assert_array_equal(reread.channel(Channel.COAT_HEIGHT), maps.channel(Channel.HEIGHT))
    numpy.testing.assert_allclose(reread.channel(Channel.COAT_COLOR)[3, 4], maps.surface.coat[:3])
    assert not reread.channel(Channel.ELEMENT).any()
