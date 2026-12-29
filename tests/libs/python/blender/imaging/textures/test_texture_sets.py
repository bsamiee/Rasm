"""Texture sets of other programs: what a file name tells, which way a normal map runs, and what a file states of the surface."""

from collections.abc import Iterable, Mapping
import math
from pathlib import Path

import numpy
from numpy.typing import NDArray
import OpenImageIO
import pytest

from rasm.records.progress import run_steps
from rasm.testing.outcomes import settled
from rasm.textures.materials.listing import Listing
from rasm.textures.materials.maps import MaterialMaps, Window
from rasm.textures.materials.profiles import TextureProfile
from rasm.textures.materials.texture_sets import texture_files, TextureSet

# --- [OPERATIONS] -----------------------------------------------------------------------


def written(folder: Path, planes: Mapping[str, NDArray[numpy.float32 | numpy.float64]]) -> list[Path]:
    """Writes pictures of 16 bits, the last of two or four channels an alpha the others are not multiplied by."""
    for name, plane in planes.items():
        image = OpenImageIO.ImageBuf(numpy.ascontiguousarray(plane, numpy.float32))
        image.specmod().alpha_channel = plane.shape[-1] - 1 if plane.shape[-1] in {2, 4} else -1
        image.specmod().attribute("oiio:UnassociatedAlpha", 1)
        assert image.write(str(folder / f"{name}.png"), "uint16")
    return sorted(folder / f"{name}.png" for name in planes)


def surface(paths: Iterable[Path], listing: Listing, /, *, size: tuple[float, float] | None = None) -> MaterialMaps:
    """Reads a set whole as surface properties."""
    return settled(TextureSet.read(paths, listing=listing, size=size).bind(lambda textures: textures.maps(listing=listing)))


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize(
    "names,kinds",
    [
        (("Metal046A_2K-PNG_Color.png", "Metal046A_2K-PNG_NormalDX.png", "Metal046A_2K-PNG_Metalness.png"), ("color", "normal_down", "metalness")),
        (("bricks.jpg", "bricks_normal.jpg", "bricks_rough.jpg"), ("color", "normal", "roughness")),
        (("preview.jpg", "bricks_normal.jpg", "bricks_rough.jpg"), (None, "normal", "roughness")),
        (("bricks.jpg", "bricks_diffuse.jpg"), (None, "color")),
        (("rusty_metal_albedo.png", "rusty_metal_roughness.png"), ("color", "roughness")),
        (("rusty_metal_roughness.png",), ("occlusion_roughness_metalness",)),
        (("T_Wall_D.tga", "T_Wall_N.tga", "T_Wall_ORM.tga"), ("color", "normal", "orm")),
        (("wood_n_stone.png", "wood_n.1001.png", "wood_c.1001.png"), (None, "normal", "color")),
        (("wall_diff_4k.jpg", "wall_arm_4k.jpg"), ("color", "arm")),
        (("wall_d.png", "wall_n.png", "wall_orm.png"), ("color", "normal", "orm")),
        (("T_Rock_D.png", "T_Rock_MRAO.png"), (None, "mrao")),
        (("T_Rock_BaseColor.png", "T_Rock_AORM.png"), ("color", "aorm")),
        (("brass_rod_1.jpg", "brass_rod_2.jpg"), (None, None)),
        (("wall-n.jpg", "wall-s.jpg"), (None, None)),
        (tuple(f"wall-{letter}.jpg" for letter in "abcdefgh"), (None,) * 8),
    ],
)
def test_file_names_tell_what_stands_nearest_their_end(names: tuple[str, ...], kinds: tuple[str | None, ...], listing: Listing) -> None:
    """Read the names of real downloads, where a material can be named after a map and a letter can count photographs."""
    assert tuple(None if file is None else file.suffix for file in settled(texture_files(map(Path, names), listing=listing)).values()) == kinds


def test_a_directx_set_becomes_properties_with_y_up(listing: Listing, tmp_path: Path) -> None:
    """Turn normals whose green runs down, and state heights in the meters those normals show."""
    depth = 0.006
    down, across = (numpy.indices((128, 256)) + 0.5) / 256
    heights = 0.5 + 0.25 * numpy.sin(math.tau * 8 * across) + 0.2 * numpy.cos(math.tau * 6 * down)
    slopes = depth * math.tau * numpy.stack((0.25 * 8 * numpy.cos(math.tau * 8 * across), -0.2 * 6 * numpy.sin(math.tau * 6 * down)), axis=-1)
    normals = numpy.dstack((-slopes[..., 0], slopes[..., 1], numpy.ones_like(heights)))
    normals /= numpy.linalg.norm(normals, axis=-1, keepdims=True)
    paths = written(tmp_path, {"Rock_Displacement": heights[..., None], "Rock_Normal_DX": 0.5 + 0.5 * normals * (1.0, -1.0, 1.0)})
    maps = surface(paths, listing, size=(1.0, 0.5))
    numpy.testing.assert_allclose(maps["geometry_normal"], normals, atol=1e-3)
    assert numpy.ptp(maps["height"]) == pytest.approx(0.9 * depth, rel=0.03)


def test_a_slope_is_whole_at_the_edge_of_a_chart_and_beside_a_gap(listing: Listing) -> None:
    """Face one way all over one plane, wherever a neighbor is missing."""
    down, across = numpy.indices((6, 8), numpy.float32)
    covered = across != 3.0
    planes = {"height": 0.0005 * across - 0.0002 * down, "coverage": covered.astype(numpy.float32)}
    maps = MaterialMaps(listing, {name: plane[..., None] for name, plane in planes.items()}, pitch=0.001, uv_map="Chart")
    normal = numpy.array((-0.5, -0.2, 1.0)) / math.hypot(0.5, 0.2, 1.0)
    sample = maps["geometry_normal"][covered]
    numpy.testing.assert_allclose(sample, numpy.broadcast_to(normal, sample.shape), atol=1e-5)


def test_a_sheen_and_a_clear_coat_reach_the_surface_through_their_own_files(listing: Listing, tmp_path: Path) -> None:
    """Weigh a tint nobody weighs by its strongest band, none where it is black, and read gloss from its other end."""
    sheen = numpy.zeros((8, 8, 3), numpy.float32)
    sheen[:, 4:] = [1.055 * part ** (1 / 2.4) - 0.055 for part in (0.1, 0.2, 0.4)]
    even = {name: numpy.full((8, 8, 3), value) for name, value in {"cloth_clearcoat": 0.7, "cloth_clearcoat_gloss": 0.9, "cloth_opacity": 0.25}.items()}
    maps = surface(written(tmp_path, {"cloth_sheen": sheen, **even}), listing)
    numpy.testing.assert_allclose(maps["fuzz_color"][0, [0, 7]], ((1.0, 1.0, 1.0, 0.0), (0.25, 0.5, 1.0, 0.4)), atol=1e-3)
    numpy.testing.assert_allclose((maps["coat_color"][0, 0, 3], maps["coat_roughness"][0, 0, 0], maps["geometry_opacity"][0, 0, 0]), (0.7, 0.1, 0.25), atol=1e-3)


@pytest.mark.parametrize("bands,own,opacity", [(1, False, 0.25), (3, True, 0.75)])
def test_a_color_is_clear_where_no_other_file_says_how_clear(listing: Listing, tmp_path: Path, bands: int, opacity: float, *, own: bool) -> None:
    """Take the alpha of a picture, a gray one too, for the opacity, unless a file of its own holds that."""
    planes = {"leaf_color": numpy.dstack((numpy.full((4, 4, bands), 0.5), numpy.full((4, 4), 0.25)))} | ({"leaf_opacity": numpy.full((4, 4, 1), 0.75)} if own else {})
    maps = surface(written(tmp_path, planes), listing)
    numpy.testing.assert_allclose(maps["geometry_opacity"], [[[opacity]]], atol=1e-4)


def test_a_cut_read_again_holds_what_its_set_states(listing: Listing, tmp_path: Path) -> None:
    """Keep the relief, the size and an even property of a written set in one part of it, and metalness beside smoothness in alpha."""
    down, across = (numpy.indices((64, 64), numpy.float32) + 0.5) / 64
    heights = (0.004 * numpy.sin(math.tau * down) * (across > 0.5) + 0.0005 * numpy.sin(math.tau * 8 * across))[..., None]
    values = {"height": heights, "specular_ior": numpy.array([[[1.7]]], numpy.float32), "base_metalness": 0.8 * down[..., None]}
    delivery = settled(run_steps(TextureProfile.named(listing)["unity"].write(MaterialMaps.of(listing, values.items(), pitch=0.002), tmp_path / "set", "Wave")))
    whole = settled(TextureSet.read(delivery.paths, listing=listing))
    (part,) = settled(whole.cut({tmp_path / "part": Window(0, 0, 24, 24)}))
    again = settled(TextureSet.read(part.files, listing=listing))
    maps, stretched = settled(again.maps(listing=listing)), settled(again.maps(depth=float(numpy.ptp(heights)), listing=listing))
    assert (numpy.ptp(maps["height"]), numpy.ptp(stretched["height"])) == pytest.approx((numpy.ptp(heights[:24, :24]),) * 2, abs=1e-6)
    numpy.testing.assert_allclose(maps["specular_ior"], [[[1.7]]], atol=1e-6)
    numpy.testing.assert_allclose(maps["base_metalness"], values["base_metalness"][:24, :24], atol=3e-3)
    assert (again.size, maps.repeats) == (pytest.approx((0.048, 0.048)), (False, False))
