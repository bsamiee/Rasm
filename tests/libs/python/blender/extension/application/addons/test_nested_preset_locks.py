"""Native preset locks on nested RNA properties."""

from typing import Annotated

import bpy
import numpy

from rasm.addons.settings.attachments import Attachment
from rasm.blender_host.plugin import Registered
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


class Exposure(bpy.types.PropertyGroup):
    """Scalar and vector values in the same exposure group."""

    gain: Annotated[float, bpy.props.FloatProperty()]
    offset: Annotated[float, bpy.props.FloatProperty()]
    weights: Annotated[tuple[float, float], bpy.props.FloatVectorProperty(size=2)]


class ImageSettings(bpy.types.PropertyGroup):
    """Image properties with a nested exposure group."""

    exposure: Annotated[Exposure, bpy.props.PointerProperty(type=Exposure)]


# --- [TESTS] ----------------------------------------------------------------------------


def test_preset_preserves_locked_nested_value(registered: Registered, scene: bpy.types.Scene) -> None:
    """Changing a preset must leave locked values untouched."""
    attachment = Attachment(key="image_settings", owner=bpy.types.Scene, form=ImageSettings)
    identity = registered((attachment,))
    attached = settled(attachment.bound(identity))
    settings = attached.struct(scene)

    settings.exposure.gain = 2.0
    settings.exposure.offset = 4.0
    settings.exposure.weights = (2.0, 4.0)
    preset = settled(attached.preset(scene))
    settings.exposure.gain = 3.0
    settings.exposure.offset = 5.0
    settings.exposure.weights = (3.0, 5.0)

    settled(attached.toggled(scene, "exposure.gain"))
    settled(attached.toggled(scene, "exposure.weights[1]"))
    assert settled(attached.locks(scene)) == {"exposure.gain", "exposure.weights"}
    assert settled(attached.applied(scene, preset))
    assert settings.exposure.gain == 3.0
    assert settings.exposure.offset == 4.0
    numpy.testing.assert_array_equal(settings.exposure.weights, (3.0, 5.0))

    settled(attached.toggled(scene, "exposure.weights"))
    assert settled(attached.applied(scene, preset))
    assert settings.exposure.gain == 3.0
    numpy.testing.assert_array_equal(settings.exposure.weights, (2.0, 4.0))
