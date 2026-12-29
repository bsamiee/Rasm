"""Materials formed by the native shader library of this workspace."""

from pathlib import Path
import shutil
import sys

import msgspec
import numpy
import pytest

from rasm.bindings.errors import NativeFailure
from rasm.records.faults import Reason
from rasm.testing.listings import material_library
from rasm.testing.outcomes import refused, settled
from rasm.textures.materials.designs import Design, Varying
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.programs import Tile

pytestmark = [pytest.mark.skipif(sys.platform != "darwin" or material_library() is None, reason="Metal device and a built material library"), pytest.mark.timeout(30, method="thread")]

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def built() -> Path:
    """Find the native library built last, by the folder and name its files share."""
    path = material_library()
    assert path is not None
    return path


@pytest.fixture(scope="module")
def library(built: Path) -> MaterialLibrary:
    """Open the library built last."""
    return settled(MaterialLibrary.open(path=built))


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_listing_of_other_headers_opens_no_library(built: Path, tmp_path: Path) -> None:
    """Refuse shaders listed for another version before any call reads a wrong layout."""
    kept = tmp_path / "aged.metallib"
    shutil.copyfile(built.with_suffix(".metallib"), kept)
    listing = msgspec.json.decode(built.with_suffix(".json").read_bytes(), type=dict[str, object])
    interface = msgspec.convert(listing["interface"], dict[str, object])
    aged = interface | {"digest": f"{int(str(interface['digest']), 16) ^ 1:x}"}
    kept.with_suffix(".json").write_bytes(msgspec.json.encode(listing | {"interface": aged}))
    refused(MaterialLibrary.open(path=built, shaders=(kept,)), Reason.INVALID, subject=str(built.with_name(f"lib{built.name}.dylib")))


def test_a_control_follows_its_picture_and_leaves_the_others_alone(library: MaterialLibrary) -> None:
    """Read each quarter of a picture at its own corner of the surface, between the control's ends."""
    quarters = numpy.array([[0.0, 1.0], [0.25, 0.75]], numpy.float32).repeat(16, axis=0).repeat(16, axis=1)[..., None]
    edge, size = "clamp", quarters.shape[0]
    roughness = Varying({"stage": "field_picture", "picture": quarters, "sides": (edge,) * 3}, ((0.0, 0.2), (1.0, 0.6)), blend="linear")
    design = settled(Design.read(library, {"formed": [{"stage": "material_texture", "base": "photograph", "roughness": roughness}]}))
    tile = Tile(texels=size, pitch=0.001, across=edge, down=edge)
    raster = settled(design.program().bind(lambda program: program.raster(tile)))
    maps = settled(raster.maps(("specular_roughness", "specular_ior")))
    numpy.testing.assert_allclose(maps["specular_roughness"][:: size - 1, :: size - 1, 0], [[0.2, 0.6], [0.3, 0.5]], atol=1e-3)
    numpy.testing.assert_allclose(maps["specular_ior"], [[[1.5]]], atol=1e-6)


def test_a_refused_control_is_named_with_its_limits(library: MaterialLibrary) -> None:
    """Report the control outside its limits by its place before any work reaches the device."""
    (fault,) = refused(Design.read(library, {"formed": [{"stage": "material_texture", "base": "photograph", "roughness": 3.0}]}), Reason.INVALID, cause=NativeFailure)
    assert isinstance(fault.cause, NativeFailure)
    assert (fault.member, fault.cause.least, fault.cause.most) == ("formed[0].roughness", 0.0, 1.0)


def test_an_unknown_name_is_answered_with_the_names_held(library: MaterialLibrary) -> None:
    """Report the settings a stage has where a caller asks for another."""
    (fault,) = refused(Design.read(library, {"formed": [{"stage": "material_texture", "base": "photogrph"}]}), Reason.INVALID, cause=NativeFailure)
    assert fault.member == "formed[0].base"
    assert "photograph" in str(fault.cause)
