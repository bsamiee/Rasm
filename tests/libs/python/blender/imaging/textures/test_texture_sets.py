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
from rasm.textures.materials.listing import Listing
from rasm.textures.materials.maps import MaterialFile, MaterialMaps, Window
from rasm.textures.materials.profiles import TextureProfile
from rasm.textures.materials.texture_sets import Area, texture_files, TextureSet

DEPTH, SIZE = 0.006, (1.0, 0.5)

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def scan(tmp_path: Path, listing: Listing) -> tuple[TextureSet, NDArray[numpy.float64]]:
    """Write a waved surface as a DirectX set, its color at twice the density, and return its true normals with y up."""
    down, across = (numpy.indices((128, 256)) + 0.5) / 256
    heights = 0.5 + 0.25 * numpy.sin(math.tau * 8 * across) + 0.2 * numpy.cos(math.tau * 6 * down)
    slopes = DEPTH * math.tau * numpy.stack((0.25 * 8 * numpy.cos(math.tau * 8 * across), -0.2 * 6 * numpy.sin(math.tau * 6 * down)), axis=-1)
    normals = numpy.dstack((-slopes[..., 0], slopes[..., 1], numpy.ones_like(heights)))
    normals /= numpy.linalg.norm(normals, axis=-1, keepdims=True)
    planes = {"Color": numpy.full((256, 512, 3), 0.5), "Displacement": heights[..., None], "Normal_DX": 0.5 + 0.5 * normals * (1.0, -1.0, 1.0)}
    for name, plane in planes.items():
        assert OpenImageIO.ImageBuf(numpy.ascontiguousarray(plane, numpy.float32)).write(str(tmp_path / f"Rock_{name}.png"), "uint16")
    return settled(TextureSet.read(sorted(tmp_path.iterdir()), size=SIZE, listing=listing)), normals


@pytest.fixture(scope="module")
def listing(tmp_path_factory: pytest.TempPathFactory) -> Listing:
    """Read the properties the shader library declares."""
    return settled(Listing.read([material_listing(tmp_path_factory.mktemp("listing") / "materials.json", "graphics/materials/texel.h")]))


# --- [OPERATIONS] -----------------------------------------------------------------------


def straight(plane: NDArray[numpy.float64], /) -> OpenImageIO.ImageBuf:
    """States the last of two or four channels as an alpha the others are not multiplied by."""
    image = OpenImageIO.ImageBuf(numpy.ascontiguousarray(plane, numpy.float32))
    image.specmod().alpha_channel = plane.shape[-1] - 1 if plane.shape[-1] in {2, 4} else -1
    image.specmod().attribute("oiio:UnassociatedAlpha", 1)
    return image


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize(
    "names,kinds",
    [
        (("Metal046A_2K-PNG_Color.png", "Metal046A_2K-PNG_NormalDX.png", "Metal046A_2K-PNG_Metalness.png"), ("color", "normal_down", "metalness")),
        (("bricks.jpg", "bricks_normal.jpg", "bricks_rough.jpg"), ("color", "normal", "roughness")),
        (("preview.jpg", "bricks_normal.jpg", "bricks_rough.jpg"), (None, "normal", "roughness")),
        (("bricks.jpg", "bricks_diffuse.jpg"), (None, "color")),
        (("metal.png", "metal_normal.png"), ("color", "normal")),
        (("rusty_metal_albedo.png", "rusty_metal_roughness.png"), ("color", "roughness")),
        (("rusty_metal_roughness.png",), ("occlusion_roughness_metalness",)),
        (("T_Wall_D.tga", "T_Wall_N.tga", "T_Wall_ORM.tga"), ("color", "normal", "orm")),
        (("wood_n_stone.png", "wood_n.1001.png", "wood_c.1001.png"), (None, "normal", "color")),
        (("wall_diff_4k.jpg", "wall_arm_4k.jpg"), ("color", "arm")),
        (("wall_d.png", "wall_n.png", "wall_orm.png"), ("color", "normal", "orm")),
        (("T_Rock_D.png", "T_Rock_MRAO.png"), (None, "mrao")),
        (("T_Rock_BaseColor.png", "T_Rock_AORM.png"), ("color", "aorm")),
        (("brass_rod_1.jpg", "brass_rod_2.jpg"), (None, None)),
        (("wall_arm_1.jpg", "wall_hand_1.jpg"), (None, None)),
        (("wall-n.jpg", "wall-s.jpg"), (None, None)),
        (tuple(f"wall-{letter}.jpg" for letter in "abcdefgh"), (None,) * 8),
    ],
)
def test_file_names_tell_what_stands_nearest_their_end(names: tuple[str, ...], kinds: tuple[str | None, ...], listing: Listing) -> None:
    """Read the names of real downloads, where a material can be named after a map and a letter can count photographs."""
    assert tuple(None if file is None else file.suffix for file in settled(texture_files(map(Path, names), listing=listing)).values()) == kinds


def test_every_map_is_cut_to_one_area_at_its_own_density(scan: tuple[TextureSet, NDArray[numpy.float64]], tmp_path: Path) -> None:
    """Start and end each window on texels of the coarsest map, and never enlarge one."""
    textures, _ = scan
    (part,) = settled(textures.cut({tmp_path / "part": Area(0.2501, 0.1, 0.25, 0.2)}, texels=4096))
    assert {part.files[path].suffix: extent for path, extent in part.extents.items()} == {"color": (128, 102), "normal_down": (64, 51), "height": (64, 51)}
    assert part.size == pytest.approx((64 / 256, 51 / 256))


def test_a_window_of_texels_needs_no_size(scan: tuple[TextureSet, NDArray[numpy.float64]], listing: Listing) -> None:
    """Cut a set nobody measured by its own texels, where an area in meters means nothing."""
    unmeasured = msgspec.structs.replace(scan[0], size=None)
    planes = settled(unmeasured.planes(Window(40, 16, 32, 24), listing=listing))
    assert {plane.shape[:2] for plane in planes.values()} == {(24, 32)}
    numpy.testing.assert_array_equal(planes["height"], settled(unmeasured.planes(listing=listing))["height"][16:40, 40:72])


@pytest.mark.parametrize("area", [None, Area(0.25, 0.1, 0.25, 0.2), Window(64, 26, 64, 51)])
def test_relief_is_measured_in_the_meters_the_normals_show(scan: tuple[TextureSet, NDArray[numpy.float64]], area: Area | Window | None, listing: Listing) -> None:
    """Fit the same depth on the whole surface and on a part of it."""
    relief = settled(scan[0].relief(area, listing=listing))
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


@pytest.mark.parametrize("points_down", [False, True])
def test_a_normal_map_tells_itself_which_way_it_points(tmp_path: Path, listing: Listing, *, points_down: bool) -> None:
    """Read the same relief from a file named `normal` alone, whichever way its green channel runs."""
    down, across = (numpy.indices((96, 128)) + 0.5) / 32
    rise = 0.4 * numpy.cos(math.tau * (across + down))
    normals = numpy.dstack((-rise, rise, numpy.ones_like(rise))) / numpy.sqrt(1.0 + 2.0 * rise**2)[..., None]
    path = tmp_path / "Slate_normal.png"
    assert OpenImageIO.ImageBuf(numpy.ascontiguousarray(0.5 + 0.5 * normals * (1.0, -1.0 if points_down else 1.0, 1.0), numpy.float32)).write(str(path), "uint16")
    maps = settled(settled(TextureSet.read([path], listing=listing)).maps(listing=listing))
    numpy.testing.assert_allclose(maps["geometry_normal"], normals, atol=1e-3)


def test_a_sheen_and_a_clear_coat_reach_the_surface_through_their_own_files(listing: Listing, tmp_path: Path) -> None:
    """Weigh a tint nobody weighs by its strongest band, none where it is black, and read gloss from its other end."""
    sheen = numpy.zeros((8, 8, 3), numpy.float32)
    sheen[:, 4:] = [1.055 * part ** (1 / 2.4) - 0.055 for part in (0.1, 0.2, 0.4)]
    planes = {"sheen": sheen, **{name: numpy.full((8, 8, 3), value, numpy.float32) for name, value in {"clearcoat": 0.7, "clearcoat_gloss": 0.9, "opacity": 0.25}.items()}}
    for name, plane in planes.items():
        assert OpenImageIO.ImageBuf(plane).write(str(tmp_path / f"cloth_{name}.png"), "uint16")
    maps = settled(settled(TextureSet.read(sorted(tmp_path.iterdir()), listing=listing)).maps(listing=listing))
    numpy.testing.assert_allclose(maps["fuzz_color"][0, [0, 7]], ((1.0, 1.0, 1.0, 0.0), (0.25, 0.5, 1.0, 0.4)), atol=1e-3)
    numpy.testing.assert_allclose((maps["coat_color"][0, 0, 3], maps["coat_roughness"][0, 0, 0], maps["geometry_opacity"][0, 0, 0]), (0.7, 0.1, 0.25), atol=1e-3)


@pytest.mark.parametrize("names,opacity", [(("leaf_color",), 0.25), (("leaf_color", "leaf_opacity"), 0.75)])
@pytest.mark.parametrize("bands", [1, 3])
def test_a_color_is_clear_where_no_other_file_says_how_clear(names: tuple[str, ...], opacity: float, bands: int, listing: Listing, tmp_path: Path) -> None:
    """Take the alpha of a gray or a colored picture for the opacity, unless a file of its own holds that."""
    planes = {"leaf_color": numpy.dstack((numpy.full((4, 4, bands), 0.5), numpy.full((4, 4), 0.25))), "leaf_opacity": numpy.full((4, 4, 1), 0.75)}
    for name in names:
        assert straight(planes[name]).write(str(tmp_path / f"{name}.png"), "uint16")
    maps = settled(settled(TextureSet.read(sorted(tmp_path.iterdir()), listing=listing)).maps(listing=listing))
    numpy.testing.assert_allclose(maps["geometry_opacity"], [[[opacity]]], atol=1e-4)


def test_a_cut_read_again_holds_what_its_set_states(listing: Listing, tmp_path: Path) -> None:
    """Keep the relief, the size and an even property of a written set in one part of it, and metalness beside smoothness in alpha."""
    down, across = (numpy.indices((64, 64), numpy.float32) + 0.5) / 64
    heights = (0.004 * numpy.sin(math.tau * down) * (across > 0.5) + 0.0005 * numpy.sin(math.tau * 8 * across))[..., None]
    surface = MaterialMaps.of(listing, {"height": heights, "specular_ior": numpy.array([[[1.7]]], numpy.float32), "base_metalness": 0.8 * down[..., None]}.items(), pitch=0.002)
    delivery = settled(run_steps(TextureProfile.named(listing)["unity"].write(surface, tmp_path / "set", "Wave")))
    whole = settled(TextureSet.read(delivery.paths, listing=listing))
    (part,) = settled(whole.cut({tmp_path / "part": Window(0, 0, 24, 24)}))
    again = settled(TextureSet.read(part.files, listing=listing))
    for depth in (None, float(numpy.ptp(heights))):
        maps = settled(again.maps(depth=depth, listing=listing))
        assert numpy.ptp(maps["height"]) == pytest.approx(numpy.ptp(heights[:24, :24]), abs=1e-6)
    numpy.testing.assert_allclose(maps["specular_ior"], [[[1.7]]], atol=1e-6)
    numpy.testing.assert_allclose(maps["base_metalness"], surface["base_metalness"][:24, :24], atol=3e-3)
    assert (again.size, maps.repeats) == (pytest.approx((0.048, 0.048)), (False, False))


@pytest.mark.parametrize("name", ["gltf", "unreal", "unity", "separate"])
def test_a_set_reads_back_as_the_surface_it_was_written_from(name: str, listing: Listing, tmp_path: Path) -> None:
    """Keep size, relief, normals, light and one highlight through a set written in bands, and what is the same everywhere beside it."""
    down, across = (numpy.indices((64, 96), numpy.float32) + 0.5) / 64
    heights = 0.004 * numpy.sin(math.tau * 2 * across + math.tau * down)[..., None]
    color = numpy.dstack((0.2 + 0.5 * down, 0.3 + 0.4 * across / 1.5, numpy.full_like(down, 0.4), numpy.ones_like(down)))
    values = {
        "base_color": color,
        "conductor": numpy.dstack((color[..., :3], (across > 0.75).astype(numpy.float32))),
        "specular_roughness": 0.2 + 0.6 * down[..., None],
        "haze": numpy.array([[(1.0, 1.0, 1.0, 0.3)]], numpy.float32),
        "haze_roughness": numpy.array([[[0.8]]], numpy.float32),
        "specular_ior": numpy.array([[[1.7]]], numpy.float32),
        "height": heights,
        "emission_color": numpy.dstack((numpy.ones((64, 96, 3)), 400.0 * (down > 0.5))),
    }
    path = tmp_path / "Wave.exr"
    settled(MaterialMaps.of(listing, values.items(), pitch=0.002).write(path))
    file = settled(MaterialFile.read(path))
    profile = TextureProfile.named(listing)[name]
    delivery = settled(run_steps(profile.write(file, tmp_path / name, "Wave", texels=96 * 10)))
    assert all(written.is_file() for written in delivery.paths)
    messages = {loss.message for loss in delivery.losses}
    assert "Wave leaves out visibility" in messages
    assert any("haze" in message for message in messages)
    whole, returned = settled(file.maps()), settled(settled(TextureSet.read(delivery.paths, listing=listing)).maps(listing=listing))
    assert (returned.pitch, returned.uv_map, returned.repeats) == (pytest.approx(0.002), None, (True, True))
    expected = {"base_color": color, "specular_roughness": whole["joined_roughness"], "geometry_normal": whole["geometry_normal"], "specular_ior": values["specular_ior"]}
    for held, plane in (expected | ({"height": heights} if "height" in profile.properties else {})).items():
        read, stated = numpy.broadcast_arrays(returned[held], plane)
        numpy.testing.assert_allclose(read, stated, atol=1e-6 if held == "height" else 8e-3, err_msg=held)
    if "emission_color" in profile.properties:
        read, stated = (light["emission_color"][..., :3] * light["emission_color"][..., 3:] for light in (returned, whole))
        numpy.testing.assert_allclose(read, stated, atol=0.5)
    assert not returned["haze"][..., 3].any()
