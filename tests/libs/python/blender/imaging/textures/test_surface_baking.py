"""Materials formed by the native shader library of this workspace."""

from collections.abc import Callable
from pathlib import Path
import shutil
import sys

import msgspec
import numpy
import pytest

from rasm.bindings.errors import NativeFailure
from rasm.records.faults import Outcome, Reason
from rasm.testing.listings import material_library
from rasm.testing.outcomes import refused, settled
from rasm.textures.materials.designs import Design, Varying
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.maps import Window
from rasm.textures.materials.programs import Atlas, Raster, Tile

pytestmark = [pytest.mark.skipif(sys.platform != "darwin" or material_library() is None, reason="Metal device and a built material library"), pytest.mark.timeout(30, method="thread")]

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def built() -> tuple[Path, Path]:
    """Find the native library and the shaders built last."""
    paths = material_library()
    assert paths is not None
    return paths


@pytest.fixture(scope="module")
def library(built: tuple[Path, Path]) -> MaterialLibrary:
    """Open the library built last."""
    native, shaders = built
    return settled(MaterialLibrary.open(native, (shaders,)))


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_listing_of_other_headers_opens_no_library(built: tuple[Path, Path], tmp_path: Path) -> None:
    """Refuse shaders listed for another version before any command exists."""
    native, shaders = built
    listing = msgspec.json.decode(shaders.with_suffix(".json").read_bytes(), type=dict[str, object])
    interface = msgspec.convert(listing["interface"], dict[str, object])
    kept = tmp_path / shaders.name
    shutil.copyfile(shaders, kept)
    aged = {**interface, "digest": f"{int(str(interface['digest']), 16) ^ 1:x}"}
    kept.with_suffix(".json").write_bytes(msgspec.json.encode({**listing, "interface": aged}))
    refused(MaterialLibrary.open(native, (kept,)), Reason.INVALID)


def test_a_control_follows_its_picture_and_leaves_the_others_alone(library: MaterialLibrary) -> None:
    """Read each quarter of a picture at its own corner of the surface, between the control's ends, in a window and whole."""
    quarters = numpy.array([[0.0, 1.0], [0.25, 0.75]], numpy.float32).repeat(16, axis=0).repeat(16, axis=1)[..., None]
    roughness = Varying({"stage": "field_picture", "picture": quarters}, ((0.0, 0.2), (1.0, 0.6)), blend="linear")
    design = settled(Design.read(library, {"formed": [{"stage": "material_texture", "base": "photograph", "roughness": roughness}]}))
    assert design.steps[0].varying.keys() == {"roughness"} == design.steps[0].changed
    assert tuple(design.pictures) == ("formed[0].roughness.field.picture",)
    raster = settled(design.program().bind(lambda program: program.raster(Tile(texels=32, width=0.032, across="clamp", down="clamp"))))
    maps = settled(raster.maps(("specular_roughness", "specular_ior")))
    numpy.testing.assert_allclose(maps["specular_roughness"][::31, ::31, 0], [[0.2, 0.6], [0.3, 0.5]], atol=1e-3)
    numpy.testing.assert_allclose(maps["specular_ior"], [[[1.5]]], atol=1e-6)
    lower = settled(raster.maps(("specular_roughness",), window=Window(0, 16, 32, 16)))
    numpy.testing.assert_array_equal(lower["specular_roughness"], maps["specular_roughness"][16:])


def test_a_control_stated_inside_nested_records_leaves_the_rest_of_the_preset(library: MaterialLibrary) -> None:
    """Change one draw of the sand in a joint, and keep the mortar and the joint around it."""
    path = "mortar.aggregate.packing.seed"
    design = settled(Design.read(library, {"formed": [{"stage": "material_pointing", "base": "lime", "mortar": {"aggregate": {"packing": {"seed": 7}}}}]}))
    step = design.steps[0]
    assert step.changed == {path}
    assert step.values == {**step.standard, path: 7}


def test_a_refused_control_is_named_with_its_limits(library: MaterialLibrary) -> None:
    """Report the control outside its limits by its place before any work reaches the device."""
    faults = refused(Design.read(library, {"formed": [{"stage": "material_texture", "base": "photograph", "roughness": 3.0}]}), Reason.INVALID, cause=NativeFailure)
    assert [fault.member for fault in faults] == ["formed[0].roughness"]
    assert "is 3, outside 0 to 1" in faults[0].message


def test_steps_of_an_object_meet_and_leave_its_gutters_as_one_window_does(library: MaterialLibrary) -> None:
    """Form an unwrapped object in several steps, also after a reading that stopped, and find the texels a lone window of it holds."""
    side = 1536
    down, across = numpy.mgrid[:side, :side]
    covered = (down % 96 > 12) & (across % 96 > 12)
    positions = numpy.stack((across * 1e-3, down * 1e-3, numpy.zeros_like(across), covered), axis=-1, dtype=numpy.float32)
    atlas = Atlas(positions, numpy.where(covered, 1 + down // 96 * 16 + across // 96, 0).astype(numpy.uint32), padding=6)
    raster = settled(Design.read(library, {"formed": [{"stage": "material_plaster"}]}).bind(Design.program).bind(lambda program: program.raster(atlas)))
    stopped = raster.reading("color")
    assert 0.0 < next(stopped) < 1.0
    stopped.close()
    whole = settled(raster.maps(("color", "height")))
    window = settled(raster.maps(("color", "height"), window=Window(0, 600, side, 200)))
    assert whole.uv_map == "UVMap"
    for name in ("color", "height"):
        numpy.testing.assert_array_equal(window[name][6:-6], whole[name][606:794], err_msg=name)


def test_an_edited_design_reads_as_a_fresh_one_over_the_texels_of_the_last(library: MaterialLibrary) -> None:
    """Change one control between two readings of a tile, and find the earlier surface as it was."""
    tile = Tile(256, width=0.3)
    design = settled(Design.read(library, {"formed": [{"stage": "material_plaster"}]}))
    raster = settled(design.program().bind(lambda program: program.raster(tile)))
    before = settled(raster.maps("height"))["height"]
    program = settled(design.edited({"formed[0].coats[0].struck": 2.0}).bind(Design.program))
    assert raster.edited is not None
    edited = settled(raster.edited(program))
    numpy.testing.assert_array_equal(settled(edited.maps("height"))["height"], settled(settled(program.raster(tile)).maps("height"))["height"])
    numpy.testing.assert_array_equal(settled(raster.maps("height"))["height"], before)


def test_an_edited_design_reads_as_a_fresh_one_over_the_texels_of_the_last(library: MaterialLibrary) -> None:
    """Change one control between two readings of a tile, and find the earlier surface as it was."""
    tile = Tile(256, width=0.3)
    design = settled(Design.read(library, {"formed": [{"stage": "material_plaster"}]}))
    raster = settled(design.program().bind(lambda program: program.raster(tile)))
    before = settled(raster.maps("height"))["height"]
    program = settled(design.edited({"formed[0].coats[0].struck": 2.0}).bind(Design.program))
    assert raster.edited is not None
    edited = settled(raster.edited(program))
    numpy.testing.assert_array_equal(settled(edited.maps("height"))["height"], settled(settled(program.raster(tile)).maps("height"))["height"])
    numpy.testing.assert_array_equal(settled(raster.maps("height"))["height"], before)


def test_designs_share_an_image_they_both_show(library: MaterialLibrary, tmp_path: Path) -> None:
    """Save two designs over one picture beside each other as one file, and read that file once for both."""
    picture = numpy.random.default_rng(3).random((32, 32, 1), numpy.float32)
    varying = Varying({"stage": "field_picture", "picture": picture}, ((0.0, 0.2), (1.0, 0.6)))
    stages = {name: {"formed": [{"stage": "material_texture", "base": "photograph", "name": name, "roughness": varying}]} for name in ("panel", "door")}
    paths = {name: settled(Design.read(library, stage).bind(lambda design, name=name: design.written(tmp_path / f"{name}.json"))) for name, stage in stages.items()}
    panel, door = (settled(Design.read(library, path).bind(Design.program)) for path in paths.values())
    assert len(tuple((tmp_path / "textures").iterdir())) == 1
    assert panel.pictures[0] is door.pictures[0]
    numpy.testing.assert_array_equal(panel.pictures[0].read(), picture)


def test_a_misspelled_option_is_refused_and_not_left_out(library: MaterialLibrary) -> None:
    """Name each wrong option, member and case together with what fits, before anything is formed."""
    program = settled(Design.read(library, {"formed": [{"stage": "material_plaster"}]}).bind(Design.program))
    raster: Callable[..., Outcome[Raster]] = program.raster
    assert "Fits: origin, turn, " in refused(raster(Tile(16), origine=(0.0, 0.0)), Reason.ABSENT, subject="raster")[0].message
    faults = refused(program.raster(Tile(16, across="periodik"), passes={"exposure": {"raduis": 0.1}}), Reason.ABSENT, subject="passes.exposure")
    assert [fault.member for fault in faults] == ["periodik", "raduis"]
