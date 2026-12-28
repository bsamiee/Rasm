"""Materials formed by the native shader library of this workspace."""

from pathlib import Path
import sys

import numpy
import pytest

from rasm.bindings.errors import NativeFailure
from rasm.records.faults import Reason
from rasm.testing.listings import material_library
from rasm.testing.outcomes import refused, settled
from rasm.textures.materials.designs import Design, Varying
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.maps import Window
from rasm.textures.materials.programs import Atlas, Tile

pytestmark = [pytest.mark.skipif(sys.platform != "darwin" or material_library() is None, reason="Metal device and a built material library"), pytest.mark.timeout(30, method="thread")]

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def library() -> MaterialLibrary:
    """Open the library built last."""
    path = material_library()
    assert path is not None
    return settled(MaterialLibrary.open(path=path))


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_saved_design_lays_its_picture_the_right_way_up(library: MaterialLibrary, tmp_path: Path) -> None:
    """Read each quarter of a picture written beside its design at its own corner of the surface, between the control's ends."""
    quarters = numpy.array([[0.0, 1.0], [0.25, 0.75]], numpy.float32).repeat(16, axis=0).repeat(16, axis=1)[..., None]
    roughness = Varying({"stage": "field_picture", "picture": quarters}, ((0.0, 0.2), (1.0, 0.6)), blend="linear")
    design = settled(Design.read(library, {"formed": [{"stage": "material_texture", "base": "photograph", "roughness": roughness}]}))
    program = settled(design.write(tmp_path / "panel.json").bind(lambda path: Design.read(library, path)).bind(Design.program))
    maps = settled(program.raster(Tile(texels=32, width=0.032, across="clamp", down="clamp")).bind(lambda raster: raster.maps("specular_roughness")))
    numpy.testing.assert_allclose(maps["specular_roughness"][::31, ::31, 0], [[0.2, 0.6], [0.3, 0.5]], atol=1e-3)


def test_a_control_stated_inside_nested_records_leaves_the_rest_of_the_preset(library: MaterialLibrary) -> None:
    """Change one draw of the sand in a joint, and keep the mortar and the joint around it."""
    path = "mortar.aggregate.packing.seed"
    design = settled(Design.read(library, {"formed": [{"stage": "material_pointing", "base": "lime", "mortar": {"aggregate": {"packing": {"seed": 7}}}}]}))
    step = design.steps[0]
    assert step.changed == {path}
    assert step.values == {**step.standard, path: 7}


def test_a_refused_control_is_named_with_its_limits(library: MaterialLibrary) -> None:
    """Report the control outside its limits by its place before any work reaches the device."""
    (fault,) = refused(Design.read(library, {"formed": [{"stage": "material_texture", "base": "photograph", "roughness": 3.0}]}), Reason.INVALID, cause=NativeFailure)
    assert isinstance(fault.cause, NativeFailure)
    assert (fault.member, fault.cause.least, fault.cause.most) == ("formed[0].roughness", 0.0, 1.0)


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
