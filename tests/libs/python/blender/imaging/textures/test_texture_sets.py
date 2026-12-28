"""Texture sets read from files: one rectangle for every map, and heights in the meters their normals show."""

import math
from pathlib import Path

import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import pytest

from rasm.rasters.analysis.texture import height_slope
from rasm.records.progress import run_steps
from rasm.testing.listings import material_listing
from rasm.testing.outcomes import settled
from rasm.textures.materials.channels import MapKind
from rasm.textures.materials.listing import Listing
from rasm.textures.materials.maps import MaterialMaps, Window
from rasm.textures.materials.profiles import TextureProfile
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


@pytest.mark.parametrize(
    "names,kinds",
    [
        (("Metal046A_2K-PNG_Color.png", "Metal046A_2K-PNG_NormalDX.png", "Metal046A_2K-PNG_Metalness.png"), (MapKind.BASE_COLOR, MapKind.NORMAL_DX, MapKind.METALLIC)),
        (("bricks.jpg", "bricks_normal.jpg", "bricks_rough.jpg"), (MapKind.BASE_COLOR, MapKind.NORMAL, MapKind.ROUGHNESS)),
        (("preview.jpg", "bricks_normal.jpg", "bricks_rough.jpg"), (None, MapKind.NORMAL, MapKind.ROUGHNESS)),
        (("bricks.jpg", "bricks_diffuse.jpg"), (None, MapKind.BASE_COLOR)),
        (("wood_n_stone.png", "wood_n.1001.png"), (None, MapKind.NORMAL)),
    ],
)
def test_file_names_tell_the_role_nearest_their_end(names: tuple[str, ...], kinds: tuple[MapKind | None, ...]) -> None:
    """Read the names of real downloads, where the material can be named after a map too."""
    assert tuple(MapKind.of_files(map(Path, names), names={MapKind.NORMAL: ("n",)}).values()) == kinds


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


def test_a_slope_is_whole_at_the_edge_of_a_chart_and_beside_a_gap() -> None:
    """Read one plane as one slope, wherever a neighbor is missing."""
    down, across = numpy.indices((6, 8), numpy.float32)
    covered = across != 3.0
    slope = height_slope(0.0005 * across - 0.0002 * down, covered, 0.001)
    numpy.testing.assert_allclose(slope[covered], numpy.broadcast_to((0.5, -0.2), (42, 2)), atol=1e-5)


@pytest.mark.parametrize("profile", TextureProfile.named().values(), ids=TextureProfile.named())
def test_maps_no_library_shaded_are_delivered_with_what_follows_from_them(profile: TextureProfile, listing: Listing, tmp_path: Path) -> None:
    """Form color, normal and roughness for the files, and tell which stored property nobody stated."""
    heights = 0.001 * numpy.sin(math.tau * numpy.arange(64, dtype=numpy.float32) / 64)[None, :, None].repeat(64, axis=0)
    maps = MaterialMaps.of(listing, {"height": heights, "base_color": numpy.full((64, 64, 4), 0.5, numpy.float32)}.items(), pitch=0.001)
    delivery = settled(run_steps(profile.write(maps, tmp_path, "Wave")))
    assert all(path.is_file() for path in delivery.paths)
    assert "Wave leaves out visibility" in {loss.message for loss in delivery.losses}
    normal = maps["geometry_normal"]
    numpy.testing.assert_allclose(-normal[0, ::16, 0] / normal[0, ::16, 2], (math.tau / 64, 0.0, -math.tau / 64, 0.0), atol=1e-3)
