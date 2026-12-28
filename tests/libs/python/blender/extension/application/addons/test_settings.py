"""Settings applied after a change, held against presets by locks, and saved as presets under a name."""

from contextlib import ExitStack
from typing import Annotated

import bpy
from expression import Ok, Option, Some
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.definitions import reconciling
from rasm.addons.settings.presets import Preset
from rasm.blender_host.addons import Registered
from rasm.blender_host.windows import Window
from rasm.datablocks.ids.references import IdReference
from rasm.records.faults import Outcome, Reason
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


class Exposure(bpy.types.PropertyGroup):
    """Scalar and vector values in the same exposure group."""

    gain: Annotated[float, bpy.props.FloatProperty()]
    offset: Annotated[float, bpy.props.FloatProperty()]
    weights: Annotated[tuple[float, float], bpy.props.FloatVectorProperty(size=2)]


class ImageSettings(bpy.types.PropertyGroup):
    """Image properties with a nested exposure group."""

    exposure: Annotated[Exposure, bpy.props.PointerProperty(type=Exposure)]


class Look(msgspec.Struct, frozen=True):
    """Record a preset saves."""

    gain: float


# --- [TESTS] ----------------------------------------------------------------------------


def test_setting_applies_after_its_editor_changed(registered: Registered, window: Window, scene: bpy.types.Scene) -> None:
    """A change waits for the main loop, and is applied though the editor it was made in shows something else by then."""
    applied: list[str] = []

    def write(handle: IdReference[bpy.types.Scene], _addon: Addon) -> Outcome[Option[str]]:
        applied.append(settled(handle.resolve()).name)
        return Ok(Some("Apply exposure"))

    exposure = Attachment(key="exposure", form=Exposure, owner=bpy.types.Scene, update=reconciling(bpy.types.Scene, write))
    settings = settled(exposure.read(registered((exposure,)), scene))
    area, region = window.area()
    with bpy.context.temp_override(window=window.native, area=area, region=region):
        settings.gain = 1.5
    area.ui_type = "TEXT_EDITOR"
    window.until(lambda: applied == [scene.name], describe=lambda: applied)


def test_a_preset_leaves_locked_settings_as_they_are(registered: Registered, scene: bpy.types.Scene) -> None:
    """A lock in a nested group holds that member alone, and one on an element of an array the whole array until it is taken off."""
    attachment = Attachment(key="image_settings", owner=bpy.types.Scene, form=ImageSettings)
    attached = settled(attachment.bound(registered((attachment,))))
    settings = attached.struct(scene)

    def values() -> tuple[float, float, tuple[float, ...]]:
        return settings.exposure.gain, settings.exposure.offset, tuple(settings.exposure.weights)

    def change(gain: float, offset: float, weights: tuple[float, float]) -> None:
        settings.exposure.gain, settings.exposure.offset, settings.exposure.weights = gain, offset, weights

    change(2.0, 4.0, (2.0, 4.0))
    preset = settled(attached.preset(scene))
    change(3.0, 5.0, (3.0, 5.0))

    settled(attached.toggled(scene, "exposure.gain"))
    settled(attached.toggled(scene, "exposure.weights[1]"))
    assert settled(attached.applied(scene, preset))
    assert values() == (3.0, 4.0, (3.0, 5.0))

    settled(attached.toggled(scene, "exposure.weights"))
    assert settled(attached.applied(scene, preset))
    assert values() == (3.0, 4.0, (2.0, 4.0))


def test_a_preset_saved_under_a_stock_name_takes_its_place_until_renamed(addon: Addon) -> None:
    """Both share one entry, as Blender gives them one file name, and a name a file already has is refused."""
    name, stock, own = "Teal & Orange", Look(1.25), Look(2.5)
    preset = Preset(key="look", decoder=msgspec.json.Decoder(Look), stock={name: stock})
    assert [shown for _, shown, *_ in preset.entries(preset.listed(addon))] == [name]
    assert settled(preset.loaded(addon, name)) == stock

    with ExitStack() as cleanup:
        saved = settled(preset.saved(addon, name, own))
        cleanup.callback(saved.unlink, missing_ok=True)
        refused(preset.saved(addon, f" {name} ", stock), Reason.UNWRITABLE)
        assert len(preset.listed(addon)) == 1
        assert settled(preset.loaded(addon, name)) == own

        renamed = settled(preset.renamed(saved, "Studio Warm"))
        cleanup.callback(renamed.unlink, missing_ok=True)
        assert settled(preset.loaded(addon, name)) == stock
        assert settled(preset.loaded(addon, "Studio Warm")) == own
