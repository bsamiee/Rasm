"""Texture sets of other programs: what a file name tells, which way a normal map runs, what a file states of the surface, and the document a set is delivered with."""

from collections.abc import Iterable, Mapping, Sequence
import math
from pathlib import Path
from types import MappingProxyType

import msgspec
import numpy
from numpy.typing import ArrayLike, NDArray
import OpenImageIO
import pytest

from rasm.records.faults import Reason
from rasm.records.progress import run_steps
from rasm.testing.outcomes import refused, settled
from rasm.textures.materials.listing import Listing
from rasm.textures.materials.maps import MaterialFile, MaterialMaps, Window
from rasm.textures.materials.profiles import TextureProfile
from rasm.textures.materials.texture_sets import read_plane, texture_files, TextureFile, TextureSet
from rasm.textures.materialx.documents import read_document
from rasm.textures.materialx.evaluation import graph_samples
from rasm.textures.materialx.surfaces import OPENPBR

# --- [OPERATIONS] -----------------------------------------------------------------------


def _picture(path: Path, plane: NDArray[numpy.float32 | numpy.float64], texts: Mapping[str, str] = MappingProxyType({}), /) -> Path:
    """Write 16 bits of each channel with straight alpha, and what the file states of itself."""
    image = OpenImageIO.ImageBuf(numpy.ascontiguousarray(plane, numpy.float32))
    image.specmod().alpha_channel = plane.shape[-1] - 1 if plane.shape[-1] in {2, 4} else -1
    image.specmod().attribute("oiio:UnassociatedAlpha", 1)
    for name, text in texts.items():
        image.specmod().attribute(name, text)
    assert image.write(str(path), "uint16"), image.geterror()
    return path


def _declared(folder: Path, file: TextureFile, lanes: Sequence[float | NDArray[numpy.float32]], texts: Mapping[str, str] = MappingProxyType({}), /) -> Path:
    """Write a file of 4 by 4 texels that states its own layout, one value or plane for each channel."""
    plane = numpy.stack([numpy.broadcast_to(lane, (4, 4)) for lane in lanes], axis=-1)
    return _picture(folder / f"wall_{file.suffix}.png", plane, {"material:texture": msgspec.json.encode(file).decode(), **texts})


def _maps(paths: Iterable[Path], listing: Listing, /, *, size: tuple[float, float] | None = None) -> MaterialMaps:
    """Read the surface properties a set of files states."""
    return settled(TextureSet.read(paths, listing=listing, size=size).bind(lambda textures: textures.maps(listing=listing)))


def _surface(folder: Path, listing: Listing, planes: Mapping[str, NDArray[numpy.float32 | numpy.float64]], /, *, size: tuple[float, float] | None = None) -> MaterialMaps:
    """Read surface properties from pictures told by their names."""
    return _maps(sorted(_picture(folder / f"{name}.png", plane) for name, plane in planes.items()), listing, size=size)


def _shaded(folder: Path, listing: Listing, name: str, values: Sequence[Sequence[float]], channels: tuple[str, ...], term: str, /) -> tuple[NDArray[numpy.float64], frozenset[str | None]]:
    """Deliver one property of two covered texels beside a hole in one file, and evaluate a shader input of its document on the two.

    Returns:
        Values of the input by texel, and the members the delivery loses.
    """
    planes = {name: numpy.array([values], numpy.float32), "coverage": numpy.array([[[1.0], [1.0], [0.0]]], numpy.float32)}
    profile = TextureProfile((TextureFile(suffix="part", channels=channels, depth="UINT16"),))
    delivery = settled(run_steps(profile.write({"Shell": MaterialMaps.of(listing, planes.items())}, folder)))
    document = read_document(delivery.paths[-1])
    (shader,) = document.getNodes(OPENPBR)
    port = shader.getInput(term)
    assert port is not None
    read = graph_samples(document, {"Chart": numpy.zeros((1, 3, 2))}, "Chart", lambda image, _: settled(read_plane(folder / image.file, color=False)))
    return numpy.asarray(read(port)[0, :2], numpy.float64), frozenset(fault.member for fault in delivery.losses)


# --- [TESTS] ----------------------------------------------------------------------------

# --- [CONVENTIONS]


@pytest.mark.parametrize(
    "maps",
    [
        {"Metal046A_2K-PNG_Color.png": "color", "Metal046A_2K-PNG_NormalDX.png": "normal_down", "Metal046A_2K-PNG_Metalness.png": "metalness"},
        {"bricks.jpg": "color", "bricks_normal.jpg": "normal", "bricks_rough.jpg": "roughness"},
        {"preview.jpg": None, "bricks_normal.jpg": "normal", "bricks_rough.jpg": "roughness"},
        {"bricks.jpg": None, "bricks_diffuse.jpg": "color"},
        {"rusty_metal_albedo.png": "color", "rusty_metal_roughness.png": "roughness"},
        {"rusty_metal_roughness.png": "occlusion_roughness_metalness"},
        {"T_Wall_D.tga": "color", "T_Wall_N.tga": "normal", "T_Wall_ORM.tga": "orm"},
        {"wood_n_stone.png": None, "wood_n.1001.png": "normal", "wood_c.1001.png": "color"},
        {"wall_diff_4k.jpg": "color", "wall_arm_4k.jpg": "arm"},
        {"wall_d.png": "color", "wall_n.png": "normal", "wall_orm.png": "orm"},
        {"T_Rock_D.png": None, "T_Rock_MRAO.png": "mrao"},
        {"T_Rock_BaseColor.png": "color", "T_Rock_AORM.png": "aorm"},
        {"brass_rod_1.jpg": None, "brass_rod_2.jpg": None},
        {"wall-n.jpg": None, "wall-s.jpg": None},
        {f"wall-{letter}.jpg": None for letter in "abcdefgh"},
    ],
    ids=", ".join,
)
def test_file_names_tell_what_stands_nearest_their_end(maps: Mapping[str, str | None], listing: Listing) -> None:
    """Read the names of real downloads, where a material can be named after a map and a letter can count photographs."""
    files = settled(texture_files(map(Path, maps), listing=listing))
    assert tuple((str(path), None if file is None else file.suffix) for path, file in files.items()) == tuple(maps.items())


def test_a_directx_set_becomes_properties_with_y_up(listing: Listing, tmp_path: Path) -> None:
    """Turn normals whose green runs down, and state heights in the meters those normals show."""
    depth = 0.006
    down, across = (numpy.indices((128, 256)) + 0.5) / 256
    heights = 0.5 + 0.25 * numpy.sin(math.tau * 8 * across) + 0.2 * numpy.cos(math.tau * 6 * down)
    slopes = depth * math.tau * numpy.stack((0.25 * 8 * numpy.cos(math.tau * 8 * across), -0.2 * 6 * numpy.sin(math.tau * 6 * down)), axis=-1)
    normals = numpy.dstack((-slopes[..., 0], slopes[..., 1], numpy.ones_like(heights)))
    normals /= numpy.linalg.norm(normals, axis=-1, keepdims=True)
    maps = _surface(tmp_path, listing, {"Rock_Displacement": heights[..., None], "Rock_Normal_DX": 0.5 + 0.5 * normals * (1.0, -1.0, 1.0)}, size=(1.0, 0.5))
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
    maps = _surface(tmp_path, listing, {"cloth_sheen": sheen, **even})
    numpy.testing.assert_allclose(maps["fuzz_color"][0, [0, 7]], ((1.0, 1.0, 1.0, 0.0), (0.25, 0.5, 1.0, 0.4)), atol=1e-3)
    numpy.testing.assert_allclose((maps["coat_color"][0, 0, 3], maps["coat_roughness"][0, 0, 0], maps["geometry_opacity"][0, 0, 0]), (0.7, 0.1, 0.25), atol=1e-3)


@pytest.mark.parametrize("bands, own, opacity", [(1, False, 0.25), (3, True, 0.75)])
def test_a_color_is_clear_where_no_other_file_says_how_clear(listing: Listing, tmp_path: Path, bands: int, opacity: float, *, own: bool) -> None:
    """Take the alpha of a picture, a gray one too, for the opacity, unless a file of its own holds that."""
    planes = {"leaf_color": numpy.dstack((numpy.full((4, 4, bands), 0.5), numpy.full((4, 4), 0.25)))} | ({"leaf_opacity": numpy.full((4, 4, 1), 0.75)} if own else {})
    maps = _surface(tmp_path, listing, planes)
    numpy.testing.assert_allclose(maps["geometry_opacity"], [[[opacity]]], atol=1e-4)


# --- [DECLARATIONS]


@pytest.mark.parametrize(
    "layout, opacity",
    [
        ('{"suffix": "color", "channels": ["color.0", "color.1", "color.2", "wear"], "color": true}', 1.0),
        ('{"suffix": "color", "channels": ["color.0", "color.1", "color.2"], "color": true}', 1.0),
        ('{"suffix": "color", "channels": ["color.9"], "color": true}', 0.25),
        ('{"suffix": "color", "channels": ["joined_roughness.1"]}', 0.25),
        ('{"suffix": "color", "channels": ["color.10"], "color": true}', 0.25),
        ('{"suffix": "color", "channels": ["color.x"], "color": true}', 0.25),
        ("rgba", 0.25),
    ],
    ids=["wear", "unused", "outside color", "outside scalar", "two digits", "nondecimal index", "no layout"],
)
def test_a_declared_layout_says_what_a_fourth_channel_holds(listing: Listing, tmp_path: Path, layout: str, opacity: float) -> None:
    """Take alpha for the opacity where the text of a file tells no layout, and keep that text."""
    path = _picture(tmp_path / "leaf_color.png", numpy.full((4, 4, 4), (0.5, 0.5, 0.5, 0.25)), {"material:texture": layout})
    textures = settled(TextureSet.read((path,), listing=listing))
    assert textures.fields == {path: {"material:texture": layout}}
    numpy.testing.assert_allclose(settled(textures.maps(listing=listing))["geometry_opacity"], [[[opacity]]], atol=1e-4)


def test_stated_opacity_and_pitch_survive_inferred_alpha_and_an_unknown_size(listing: Listing, tmp_path: Path) -> None:
    """Keep the stated opacity ahead of the picture's alpha and use the texel pitch when no surface size is available."""
    fields = {"material:texel": '{"geometry_opacity":[0.625]}', "material:texel-meters": "0.002"}
    path = _picture(tmp_path / "leaf_color.png", numpy.full((3, 5, 4), (0.5, 0.5, 0.5, 0.25)), fields)
    textures = settled(TextureSet.read((path,), listing=listing))
    assert textures.size == pytest.approx((0.01, 0.006))
    maps = settled(msgspec.structs.replace(textures, size=None).maps(listing=listing))
    assert (maps.extent, maps.pitch, maps["geometry_opacity"].item()) == ((3, 5), 0.002, 0.625)


def test_samples_and_components_override_individual_lanes_of_a_whole_conductor(listing: Listing, tmp_path: Path) -> None:
    """Take red from the picture, metalness from its component, and green and blue from the stated conductor ahead of the shared color."""
    fields = {"material:texel": '{"conductor":[0.125,0.25,0.5,0.875]}', "material:components": '{"conductor.0":0.625,"base_metalness.0":0.375}'}
    file = TextureFile(suffix="metal", channels=("conductor.0", "color.1", "color.2"), depth="uint16")
    red = numpy.array([0.8, 0.6, 0.4, 0.2], numpy.float32)
    maps = _maps((_declared(tmp_path, file, (red, 0.4, 0.6), fields),), listing)
    expected = numpy.stack(numpy.broadcast_arrays(red, 0.25, 0.5, 0.375), axis=-1)
    numpy.testing.assert_allclose(maps["conductor"], numpy.broadcast_to(expected, (4, 4, 4)), atol=1e-5)
    numpy.testing.assert_array_equal(maps["base_metalness"], 0.375)


def test_shared_color_is_corrected_for_interior_haze_only_on_the_body(listing: Listing, tmp_path: Path) -> None:
    """Recover the body through a haze that transmits three quarters of red, seven eighths of green and all blue."""
    fields = {"material:texel": '{"haze":[0,0.5,1,0.5],"haze_within":[0.5]}'}
    file = TextureFile(suffix="shared", channels=("color.0", "color.1", "color.2"), depth="uint16")
    maps = _maps((_declared(tmp_path, file, (0.3, 0.525, 0.8), fields),), listing)
    numpy.testing.assert_allclose(maps["base_color"], [[[0.4, 0.6, 0.8, 1.0]]], atol=2e-5)
    numpy.testing.assert_allclose(maps["conductor"][..., :3], [[[0.3, 0.525, 0.8]]], atol=1e-5)


@pytest.mark.parametrize("fields, luminance", [({}, 203.0), ({"material:emission_luminance": "0"}, 0.0), ({"material:emission_luminance": "42"}, 42.0)], ids=["absent", "zero", "positive"])
def test_only_missing_luminance_uses_the_default_white(listing: Listing, tmp_path: Path, fields: Mapping[str, str], luminance: float) -> None:
    """Read zero as an explicit luminance beside a nonzero emission color."""
    file = TextureFile(suffix="glow", channels=("emission_color.0", "emission_color.1", "emission_color.2"))
    maps = _maps((_declared(tmp_path, file, (0.2, 0.4, 0.6), fields),), listing)
    numpy.testing.assert_allclose(maps["emission_color"], [[[0.2, 0.4, 0.6, luminance]]], atol=1e-5)


@pytest.mark.parametrize("value", ["dark", "null", "-1", "1e39"], ids=["malformed", "null", "negative", "overflow"])
def test_malformed_luminance_identifies_the_field(listing: Listing, tmp_path: Path, value: str) -> None:
    """Report invalid luminance when reading the surface from a recognized picture."""
    path = _picture(tmp_path / "wall_color.png", numpy.ones((4, 4, 3)), {"material:emission_luminance": value})
    textures = settled(TextureSet.read((path,), listing=listing))
    refused(textures.maps(listing=listing), Reason.INVALID, subject="material:emission_luminance", cause=msgspec.DecodeError)


@pytest.mark.parametrize("step", [1, -1], ids=["in order", "reversed"])
def test_a_raw_lane_counts_before_the_color_body_and_metal_share(listing: Listing, tmp_path: Path, step: int) -> None:
    """Give the red of the body from its own file and that of the metal from the shared one, with the green and blue of both in a third."""
    lanes = {("base_color.0",): (0.2,), ("color.0",): (0.8,), ("color.1", "color.2"): (0.4, 0.6, 0.6)}
    paths = [_declared(tmp_path, TextureFile(suffix=f"part{index}", channels=channels, depth="uint16"), values) for index, (channels, values) in enumerate(lanes.items())]
    maps = _maps(paths[::step], listing)
    numpy.testing.assert_allclose(maps["base_color"][0, 0], (0.2, 0.4, 0.6, 1.0), atol=1e-4)
    numpy.testing.assert_allclose((*maps["conductor"][0, 0, :3], *maps["conductor_weight"][0, 0]), (0.8, 0.4, 0.6, 1.0), atol=1e-4)


@pytest.mark.parametrize("step", [1, -1], ids=["in order", "reversed"])
def test_each_component_comes_from_its_own_best_channel(listing: Listing, tmp_path: Path, step: int) -> None:
    """Read a varying green between constants, the deeper of two heights in its own range, zero sky as stated, and a rise beside the normal that tells the other."""
    ramp = numpy.linspace(0.0, 1.0, 16, dtype=numpy.float32).reshape(4, 4)
    even = {"coat_color.0": 0.2, "coat_color.2": 0.6, "coat_color.3": 0.4, "geometry_opacity.0": 0.25}
    files: Mapping[TextureFile, tuple[Sequence[float | NDArray[numpy.float32]], Mapping[str, str]]] = {
        TextureFile(suffix="tint", channels=("coat_color.1", "height"), depth="uint8"): (
            (ramp, 1.0, 1.0),
            {"material:height.0": "[0.0, 0.5]", "material:components": msgspec.json.encode(even).decode()},
        ),
        TextureFile(suffix="mask", channels=("visibility", "coverage", "height"), depth="uint16"): ((0.0, 0.375, ramp), {"material:height.0": "[-0.01, 0.03]"}),
        TextureFile(suffix="tilt", channels=("slope.0", "-geometry_normal.1", "geometry_normal.2"), depth="uint16"): ((0.625, 0.2, 0.9), {"material:slope.0": "[-1.0, 1.0]"}),
    }
    paths = [_declared(tmp_path, file, *stated) for file, stated in files.items()]
    textures = settled(TextureSet.read(paths[::step], listing=listing))
    maps, height = settled(textures.maps(listing=listing)), (0.04 * ramp - 0.01)[..., None]
    tint = numpy.stack(numpy.broadcast_arrays(0.2, ramp, 0.6, 0.4), axis=-1)
    expected: Mapping[str, ArrayLike] = {"coat_color": tint, "height": height, "coat_height": height, "coverage": 0.375, "visibility": 0.0, "geometry_opacity": 0.25, "slope": (0.25, 0.75)}
    assert textures.files == dict(zip(paths, files, strict=True))
    for name, plane in expected.items():
        numpy.testing.assert_allclose(maps[name], numpy.broadcast_to(plane, maps[name].shape), atol=1e-4, err_msg=name)


@pytest.mark.parametrize(
    "best, code, other",
    [
        (TextureFile(suffix="b", channels=("-base_metalness",), depth="UINT16"), 0.75, TextureFile(suffix="a", channels=("base_metalness",))),
        (TextureFile(suffix="b", channels=("-base_metalness",)), 0.75, TextureFile(suffix="a", channels=("base_metalness",), color=True)),
        (TextureFile(suffix="b", channels=("base_metalness",)), 0.25, TextureFile(suffix="a", channels=("-base_metalness",))),
        (TextureFile(suffix="a", channels=("base_metalness",)), 0.25, TextureFile(suffix="b", channels=("base_metalness",))),
        (TextureFile(suffix="b", channels=("conductor.3",), depth="UINT16"), 0.25, TextureFile(suffix="a", channels=("base_metalness",))),
    ],
    ids=["more bits", "numbers before a display color", "the usual way round", "the first suffix", "another name of the component"],
)
def test_the_better_of_two_declared_channels_is_read(listing: Listing, tmp_path: Path, best: TextureFile, code: float, other: TextureFile) -> None:
    """Choose the same file for a component whichever comes first."""
    paths = [_declared(tmp_path, best, (code,)), _declared(tmp_path, other, (0.9,))]
    assert [_maps(order, listing)["base_metalness"].item() for order in (paths, paths[::-1])] == pytest.approx([0.25, 0.25], abs=1e-4)


def test_a_file_of_an_unknown_depth_is_refused(listing: Listing, tmp_path: Path) -> None:
    """Name the file and the depth it states, as its rank beside another file depends on it."""
    path = _declared(tmp_path, TextureFile(suffix="metal", channels=("base_metalness",), depth="uint12"), (0.5,))
    (fault,) = refused(TextureSet.read((path,), listing=listing), Reason.INVALID, subject=str(path))
    assert (fault.member, fault.cause) == ("depth", "uint12")


# --- [CUTS]


def test_a_cut_read_again_holds_what_its_set_states(listing: Listing, tmp_path: Path) -> None:
    """Keep the relief, the size and an even property of a written set in one part of it, and metalness beside smoothness in alpha."""
    down, across = (numpy.indices((64, 64), numpy.float32) + 0.5) / 64
    heights = (0.004 * numpy.sin(math.tau * down) * (across > 0.5) + 0.0005 * numpy.sin(math.tau * 8 * across))[..., None]
    values = {"height": heights, "specular_ior": numpy.array([[[1.7]]], numpy.float32), "base_metalness": 0.8 * down[..., None]}
    delivery = settled(run_steps(TextureProfile.named(listing)["unity"].write({"Wave": MaterialMaps.of(listing, values.items(), pitch=0.002)}, tmp_path / "set")))
    whole = settled(TextureSet.read(delivery.paths, listing=listing))
    (part,) = settled(whole.cut({tmp_path / "part": Window(0, 0, 24, 24)}))
    again = settled(TextureSet.read(part.files, listing=listing))
    maps, stretched = settled(again.maps(listing=listing)), settled(again.maps(depth=float(numpy.ptp(heights)), listing=listing))
    assert (numpy.ptp(maps["height"]), numpy.ptp(stretched["height"])) == pytest.approx((numpy.ptp(heights[:24, :24]),) * 2, abs=1e-6)
    numpy.testing.assert_allclose(maps["specular_ior"], [[[1.7]]], atol=1e-6)
    numpy.testing.assert_allclose(maps["base_metalness"], values["base_metalness"][:24, :24], atol=3e-3)
    assert (again.size, maps.repeats) == (pytest.approx((0.048, 0.048)), (False, False))


@pytest.mark.parametrize("fields", [{}, {"material:texture": '{"suffix":"color","channels":["color.9"]}'}], ids=["absent", "malformed"])
def test_a_cut_keeps_what_names_alone_told(listing: Listing, tmp_path: Path, fields: Mapping[str, str]) -> None:
    """Keep inferred alpha and sheen through a cut without replacing the original layout text."""
    lanes = {"leaf_color": (0.5, 0.5, 0.5, 0.25), "leaf_sheen": tuple(1.055 * part ** (1 / 2.4) - 0.055 for part in (0.1, 0.2, 0.4))}
    paths = [_picture(tmp_path / f"{name}.png", numpy.full((4, 4, len(values)), values), fields) for name, values in lanes.items()]
    (part,) = settled(TextureSet.read(paths, listing=listing).bind(lambda whole: whole.cut({tmp_path / "part": Window(0, 0, 2, 2)})))
    for piece in (part, settled(TextureSet.read(part.files, listing=listing))):
        assert {piece.fields[path].get("material:texture") for path in piece.files} == {fields.get("material:texture")}
        maps = settled(piece.maps(listing=listing))
        numpy.testing.assert_allclose((*maps["geometry_opacity"][0, 0], *maps["fuzz_color"][0, 0]), (0.25, 0.25, 0.5, 1.0, 0.4), atol=1e-3)


def test_pieces_of_files_that_share_a_name_stay_apart(listing: Listing, tmp_path: Path) -> None:
    """Number two pictures that both become PNG, past the number a third one has in its name."""
    metal, sky = ({"material:texture": msgspec.json.encode(TextureFile(suffix="roughness", channels=(name,))).decode()} for name in ("base_metalness", "visibility"))
    rows: tuple[tuple[str, float, Mapping[str, str]], ...] = (("leaf_roughness.png", 0.25, metal), ("leaf_roughness.1.png", 0.5, sky), ("leaf_roughness.tif", 0.75, {}))
    paths = [_picture(tmp_path / name, numpy.full((4, 4, 1), value), texts) for name, value, texts in rows]
    (part,) = settled(TextureSet.read(paths, listing=listing).bind(lambda whole: whole.cut({tmp_path / "part": Window(0, 0, 2, 2)})))
    maps = _maps(part.files, listing)
    assert [maps[name].item() for name in ("base_metalness", "visibility", "specular_roughness")] == pytest.approx([0.25, 0.5, 0.75], abs=1e-4)
    assert tuple(part.files)[1].name == "leaf_roughness.1.png"


# --- [DOCUMENTS]


@pytest.mark.parametrize("reopened", [False, True], ids=["from memory", "from a file"])
@pytest.mark.parametrize(
    "sky, covered, stated, lost",
    [((0.5, 0.5), (1.0, 1.0), 0.5, False), ((0.0, 0.0), (1.0, 1.0), 0.0, False), ((0.5, 0.0), (1.0, 0.0), 0.5, False), ((1.0, 1.0), (1.0, 1.0), None, False), ((0.5, 0.25), (1.0, 1.0), None, True)],
    ids=["half", "none", "half beside a hole", "all", "two shares"],
)
def test_a_document_states_what_is_even_and_no_file_holds(
    listing: Listing, tmp_path: Path, sky: tuple[float, float], covered: tuple[float, float], stated: float | None, *, lost: bool, reopened: bool
) -> None:
    """Sink a surface by one height and shade it by its share of the sky, without a picture of either."""
    planes = {"height": (-0.02, -0.02), "visibility": sky, "coverage": covered}
    maps = MaterialMaps.of(listing, ((name, numpy.tile(numpy.array(row, numpy.float32), (4, 2))[..., None]) for name, row in planes.items()), pitch=0.001)
    source = settled(maps.write(tmp_path / "Shell.exr").bind(lambda path: MaterialFile.read(path, listing))) if reopened else maps
    delivery = settled(run_steps(TextureProfile(()).write({"Shell": source}, tmp_path)))
    (path,) = delivery.paths
    document = read_document(path)
    (relief,), output = document.getNodes("displacement"), document.getOutput("occlusion")
    seen = None if output is None else graph_samples(document, {}, "", lambda _image, at: at)(output).item()
    assert (relief.getInputValue("displacement"), seen) == (pytest.approx(-0.02), stated)
    assert {fault.member for fault in delivery.losses} & {"height", "visibility"} == ({"visibility"} if lost else set())


def test_a_surface_is_formed_with_its_share_of_the_sky_for_any_profile(listing: Listing) -> None:
    """Ask for what the document states beside its shader, though no file of the set holds it."""
    assert "visibility" in TextureProfile(()).sources(listing)


@pytest.mark.parametrize(
    "channels, down, lost",
    [
        (("geometry_normal.0", "geometry_normal.1", "geometry_normal.2"), (0.5, 0.25), False),
        (("geometry_normal.0", "geometry_normal.1"), (0.5, 0.25), False),
        (("slope.0", "slope.1"), (0.5, 0.25), False),
        (("slope.0", "-geometry_normal.1", "geometry_normal.2"), (0.5, 0.25), False),
        (("slope.0",), (0.375, 0.375), True),
    ],
    ids=["a whole normal", "two parts of a normal", "two slopes", "a slope beside a normal", "one slope"],
)
def test_a_document_faces_the_way_its_files_tell(listing: Listing, tmp_path: Path, channels: tuple[str, ...], down: tuple[float, float], *, lost: bool) -> None:
    """Join a direction from its components, its slopes or some of both, with the mean of the covered texels for a slope no file holds."""
    across = (0.25, -0.5)
    normals, losses = _shaded(tmp_path, listing, "slope", ((across[0], 0.5), (across[1], 0.25), (4.0, 4.0)), channels, "geometry_normal")
    expected = numpy.column_stack((numpy.negative(across), down, (1.0, 1.0)))
    numpy.testing.assert_allclose(normals, expected / numpy.linalg.norm(expected, axis=-1, keepdims=True), atol=1e-4)
    assert ("slope" in losses) == lost


def test_a_document_joins_one_channel_with_the_covered_means_of_the_others(listing: Listing, tmp_path: Path) -> None:
    """Keep the green of a file on each texel, and leave the color of a hole out of the red beside it."""
    colors, losses = _shaded(tmp_path, listing, "base_color", ((0.2, 0.1, 0.6, 1.0), (0.6, 0.5, 0.6, 1.0), (1.0, 1.0, 1.0, 1.0)), ("base_color.1",), "base_color")
    numpy.testing.assert_allclose(colors, ((0.4, 0.1, 0.6), (0.4, 0.5, 0.6)), atol=1e-4)
    assert "base_color" in losses
