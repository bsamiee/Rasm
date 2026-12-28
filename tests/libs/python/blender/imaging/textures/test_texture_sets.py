"""Texture sets read from files: one rectangle for every map, and heights in the meters their normals show."""

import math
from pathlib import Path

import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import pytest

from rasm.testing.outcomes import settled
from rasm.testing.shaders import material_listing
from rasm.textures.materials.channels import MapKind
from rasm.textures.materials.listing import Listing
from rasm.textures.materials.maps import Window
from rasm.textures.materials.texture_sets import Area, TextureSet

DEPTH, SIZE = 0.006, (1.0, 0.5)

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def scan(tmp_path: Path) -> tuple[TextureSet, NDArray[numpy.float64]]:
    """Write a waved surface as a DirectX set, its color at twice the density, and return its true normals with y up."""
    down, across = (numpy.indices((128, 256)) + 0.5) / 256
    heights = 0.5 + 0.25 * numpy.sin(math.tau * 8 * across) + 0.2 * numpy.cos(math.tau * 6 * down)
    slopes = DEPTH * math.tau * numpy.stack((0.25 * 8 * numpy.cos(math.tau * 8 * across), -0.2 * 6 * numpy.sin(math.tau * 6 * down)), axis=-1)
    normals = numpy.dstack((-slopes[..., 0], slopes[..., 1], numpy.ones_like(heights)))
    normals /= numpy.linalg.norm(normals, axis=-1, keepdims=True)
    planes = {"Color": numpy.full((256, 512, 3), 0.5), "Displacement": heights[..., None], "Normal_DX": 0.5 + 0.5 * normals * (1.0, -1.0, 1.0)}
    for name, plane in planes.items():
        assert OpenImageIO.ImageBuf(numpy.ascontiguousarray(plane, numpy.float32)).write(str(tmp_path / f"Rock_{name}.png"), "uint16")
    return settled(TextureSet.read(sorted(tmp_path.iterdir()), size=SIZE)), normals


@pytest.fixture(scope="module")
def listing(tmp_path_factory: pytest.TempPathFactory) -> Listing:
    """Read the properties the shader library declares."""
    return settled(Listing.read([material_listing(tmp_path_factory.mktemp("listing") / "materials.json")]))


# --- [TESTS] ----------------------------------------------------------------------------


def test_every_map_is_cut_to_one_area_at_its_own_density(scan: tuple[TextureSet, NDArray[numpy.float64]], tmp_path: Path) -> None:
    """Start and end each window on texels of the coarsest map, and never enlarge one."""
    textures, _ = scan
    (part,) = settled(textures.cut({tmp_path / "part": Area(0.2501, 0.1, 0.25, 0.2)}, texels=4096))
    assert part.extents == {MapKind.BASE_COLOR: (128, 102), MapKind.NORMAL_DX: (64, 51), MapKind.DISPLACEMENT: (64, 51)}
    assert part.size == pytest.approx((64 / 256, 51 / 256))


def test_a_window_of_texels_needs_no_size(scan: tuple[TextureSet, NDArray[numpy.float64]]) -> None:
    """Cut a set nobody measured by its own texels, where an area in meters means nothing."""
    unmeasured = msgspec.structs.replace(scan[0], size=None)
    planes = settled(unmeasured.planes(Window(40, 16, 32, 24)))
    assert {plane.shape[:2] for plane in planes.values()} == {(24, 32)}
    numpy.testing.assert_array_equal(planes[MapKind.DISPLACEMENT], settled(unmeasured.planes())[MapKind.DISPLACEMENT][16:40, 40:72])


@pytest.mark.parametrize("area", [None, Area(0.25, 0.1, 0.25, 0.2), Window(64, 26, 64, 51)])
def test_relief_is_measured_in_the_meters_the_normals_show(scan: tuple[TextureSet, NDArray[numpy.float64]], area: Area | Window | None) -> None:
    """Fit the same depth on the whole surface and on a part of it."""
    relief = settled(scan[0].relief(area))
    assert relief.depth == pytest.approx(DEPTH, rel=0.02)
    assert relief.agreement == pytest.approx(1.0, abs=1e-3)


def test_a_directx_set_becomes_properties_with_y_up(scan: tuple[TextureSet, NDArray[numpy.float64]], listing: Listing) -> None:
    """Turn the normals and state heights in meters below the surface."""
    textures, normals = scan
    maps = settled(textures.maps(listing=listing))
    numpy.testing.assert_allclose(maps["geometry_normal"], normals, atol=1e-3)
    assert numpy.ptp(maps["height"]) == pytest.approx(0.9 * DEPTH, rel=0.03)
    assert maps.pitch == pytest.approx(1 / 256)
