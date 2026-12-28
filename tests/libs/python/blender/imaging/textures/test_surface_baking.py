"""Materials formed by the native shader library of this workspace."""

from pathlib import Path
import shutil
import sys

import msgspec
import numpy
import pytest

from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled
from rasm.testing.shaders import material_library
from rasm.textures.errors import MaterialFailure
from rasm.textures.materials.designs import Design, Varying
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Listing
from rasm.textures.materials.programs import Tile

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
    listing = settled(Listing.read([shaders.with_suffix(".json")]))
    kept = tmp_path / shaders.name
    shutil.copyfile(shaders, kept)
    aged = msgspec.structs.replace(listing.interface, digest=f"{int(listing.interface.digest, 16) ^ 1:x}")
    kept.with_suffix(".json").write_bytes(msgspec.json.encode(msgspec.structs.replace(listing, interface=aged)))
    refused(MaterialLibrary.open(native, (kept,)), Reason.FAILED)


def test_a_control_follows_its_picture_and_leaves_the_others_alone(library: MaterialLibrary) -> None:
    """Read each quarter of a picture at its own corner of the surface, between the control's ends, in a window and whole."""
    quarters = numpy.array([[0.0, 1.0], [0.25, 0.75]], numpy.float32).repeat(16, axis=0).repeat(16, axis=1)[..., None]
    roughness = Varying({"kind": "image", "image": quarters}, 0.2, 0.6)
    design = settled(Design.read(library, {"formed": [{"stage": "material_texture", "base": "photograph", "roughness": roughness}]}))
    assert design.steps[0].varying.keys() == {"roughness"} == design.steps[0].changed
    assert tuple(design.pictures) == ("formed[0].roughness.field.image",)
    raster = settled(design.program().bind(lambda program: program.raster(Tile(texels=32, width=0.032), across="clamp", down="clamp")))
    maps = settled(raster.maps(("specular_roughness", "specular_ior")))
    numpy.testing.assert_allclose(maps["specular_roughness"][::31, ::31, 0], [[0.2, 0.6], [0.3, 0.5]], atol=1e-3)
    numpy.testing.assert_allclose(maps["specular_ior"], [[[1.5]]], atol=1e-6)
    lower = settled(raster.maps(("specular_roughness",), window=(0, 16, 32, 16)))
    numpy.testing.assert_array_equal(lower["specular_roughness"], maps["specular_roughness"][16:])


def test_a_control_stated_inside_nested_records_leaves_the_rest_of_the_preset(library: MaterialLibrary) -> None:
    """Change one draw of the sand in a joint, and keep the mortar, the joint and the brick around it."""
    path = "pointing.mortar.sand.seed"
    design = settled(Design.read(library, {"formed": [{"stage": "material_brick", "base": "handmade", "pointing": {"mortar": {"sand": {"seed": 7}}}}]}))
    step = design.steps[0]
    assert step.changed == {path}
    assert step.values == {**step.standard, path: 7}


def test_a_refused_control_is_named_with_its_limits(library: MaterialLibrary) -> None:
    """Report the control outside its limits by its place before any work reaches the device."""
    faults = refused(Design.read(library, {"formed": [{"stage": "material_texture", "base": "photograph", "roughness": 3.0}]}), Reason.FAILED, cause=MaterialFailure)
    assert [fault.member for fault in faults] == ["formed[0].roughness"]
    assert "is 3, outside 0 to 1" in faults[0].message
