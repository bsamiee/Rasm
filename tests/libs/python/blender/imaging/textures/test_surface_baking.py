"""Materials formed by the native shader library of this workspace."""

import copy
import sys

import numpy
import pytest

from rasm.testing.outcomes import settled
from rasm.testing.shaders import material_library
from rasm.textures.materials.graphs import Domain, Material
from rasm.textures.materials.listing import Noise, Varying

if sys.platform == "darwin":
    from rasm.textures.materials.library import MaterialLibrary

pytestmark = pytest.mark.skipif(sys.platform != "darwin" or material_library() is None, reason="Metal device and a built material library")

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def library() -> "MaterialLibrary":
    """Open the library built last."""
    paths = material_library()
    assert paths is not None
    native, shaders = paths
    return settled(MaterialLibrary.open(native, (shaders,)))


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_control_follows_its_field_over_the_surface(library: "MaterialLibrary") -> None:
    """Vary one control between its ends while the rest of the finish stays as its preset states."""
    stage = library.listing.stages["stone_finish"]
    honed = stage.presets["honed"]
    domain = Domain(shape=(32, 32), texel=0.001)
    flat, varied = (
        settled(library.bake(Material(stage=stage, controls=controls), domain, channels=("specular_roughness", "base_color")))
        for controls in (honed, copy.replace(honed, roughness=Varying(0.1, 0.9, Noise(0.01, seed=4))))
    )
    assert "specular_roughness" not in flat.varying
    assert numpy.ptp(varied["specular_roughness"]) > 0.1


def test_a_refused_control_is_named_with_its_limits(library: "MaterialLibrary") -> None:
    """Report the control outside its limits before any work reaches the device."""
    stage = library.listing.stages["stone_finish"]
    outcome = library.bake(Material(stage=stage, controls=copy.replace(stage.presets["honed"], roughness=3.0)), Domain(shape=(32, 32), texel=0.001))
    assert "roughness" in " ".join(fault.message for fault in outcome.swap().default_value(()))
