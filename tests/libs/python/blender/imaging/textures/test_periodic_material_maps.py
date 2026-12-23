"""Material map extension over periodic UV boundaries."""

import math

import numpy
import pytest

from rasm.textures.materials.maps import MaterialMaps

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("periodic", [(False, False), (False, True), (True, False), (True, True)])
@pytest.mark.parametrize("radius", [0.0, 1.0, math.sqrt(2), math.inf])
def test_extension_copies_the_nearest_covered_texel_over_the_requested_edges(periodic: tuple[bool, bool], radius: float) -> None:
    """Wrap the nearest covered texel only across the selected edges."""
    shape = (6, 8)
    painted = numpy.array(((0, 0), (2, 3)))
    background = numpy.array((-1.0, 0.25, 0.125, 0.0), dtype=numpy.float32)
    base = numpy.broadcast_to(background, (*shape, 4)).copy()
    base[painted[:, 0], painted[:, 1]] = ((0.125, 0.25, 0.75, 0.375), (0.75, 0.5, 0.125, 0.875))
    maps = MaterialMaps(base=base, properties=base * 2.0, direction=base * -3.0, features=base * 4.0, coating=base * -5.0, coat_transmission=base * 6.0)

    delta = numpy.abs(numpy.indices(shape)[..., None] - painted.T[:, None, None, :])
    cycles = numpy.array(shape)[:, None, None, None]
    wrapped = numpy.where(numpy.array(periodic)[:, None, None, None], numpy.minimum(delta, cycles - delta), delta)
    distances = numpy.hypot(wrapped[0], wrapped[1])
    nearest = painted[distances.argmin(axis=-1)]
    available = distances.min(axis=-1) <= radius
    rows, columns = numpy.where(available[..., None], nearest, numpy.moveaxis(numpy.indices(shape), 0, -1)).transpose(2, 0, 1)

    extended = maps.extended(radius, periodic=periodic)
    assert extended.planes.keys() == maps.planes.keys()
    for name in ("base", "direction", "features", "coating", "coat_transmission"):
        numpy.testing.assert_array_equal(extended.planes[name], maps.planes[name][rows, columns], err_msg=name)
    numpy.testing.assert_array_equal(extended.properties[..., :3], maps.properties[rows, columns, :3])
    numpy.testing.assert_array_equal(extended.properties[..., 3], maps.properties[..., 3])
