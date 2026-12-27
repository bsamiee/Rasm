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
from rasm.textures.materials.library import MaterialFailure, MaterialLibrary
from rasm.textures.materials.listing import Image, Listing, Varying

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
    """Read each quarter of a picture at its own corner of the surface, between the control's ends."""
    quarters = numpy.array([[0.0, 1.0], [0.25, 0.75]], numpy.float32).repeat(16, axis=0).repeat(16, axis=1)[..., None]
    pictured = library.material("material_texture", "photograph", roughness=Varying(0.2, 0.6, Image(quarters)))
    maps = settled(library.bake(pictured, texels=32, width=0.032, across="clamp", down="clamp", channels=("specular_roughness", "specular_ior")))
    corners = maps["specular_roughness"][::31, ::31, 0]
    numpy.testing.assert_allclose(corners, [[0.2, 0.6], [0.3, 0.5]], atol=1e-3)
    numpy.testing.assert_allclose(maps["specular_ior"], [[[1.5]]], atol=1e-6)


def test_a_refused_control_is_named_with_its_limits(library: MaterialLibrary) -> None:
    """Report the control outside its limits before any work reaches the device."""
    pictured = library.material("material_texture", "photograph", roughness=3.0)
    faults = refused(library.bake(pictured, texels=32), Reason.FAILED, subject=pictured.stage.name, cause=MaterialFailure)
    assert len(faults) == 1
    assert "roughness leaves its limits 0 to 1 or varies as another type" in faults[0].message
