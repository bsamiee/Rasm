"""Settings applied after a change, held against presets by locks, and saved as presets under a name."""

from contextlib import ExitStack
from typing import Annotated

from bl_operators.presets import AddPresetBase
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

# --- [TYPES] ----------------------------------------------------------------------------


class Look(msgspec.Struct, frozen=True, kw_only=True):
    """Record a preset saves."""

    gain: float
    offset: float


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


def test_preset_preserves_locked_nested_value(registered: Registered, scene: bpy.types.Scene) -> None:
    """A lock in a nested group holds that member alone, and one on an element of an array the whole array until it is taken off."""
    attachment = Attachment(key="image_settings", owner=bpy.types.Scene, form=ImageSettings)
    addon = registered((attachment,))
    settings, held = settled(attachment.read(addon, scene)), settled(attachment.values(addon, scene))
    initial, edited = (2.0, 4.0, (6.0, 8.0)), (3.0, 5.0, (7.0, 9.0))
    settings.exposure.gain, settings.exposure.offset, settings.exposure.weights = initial
    preset = settled(held.preset)
    settings.exposure.gain, settings.exposure.offset, settings.exposure.weights = edited

    settled(held.toggle_lock("exposure.gain"))
    settled(held.toggle_lock("exposure.weights[1]"))
    assert settled(held.locks) == {"exposure.gain", "exposure.weights"}
    assert settled(held.apply(preset))
    assert (settings.exposure.gain, settings.exposure.offset, *settings.exposure.weights) == (edited[0], initial[1], *edited[2])

    settled(held.toggle_lock("exposure.weights"))
    assert settled(held.apply(preset))
    assert (settings.exposure.gain, settings.exposure.offset, *settings.exposure.weights) == (edited[0], initial[1], *initial[2])


def test_user_preset_shadows_stock_and_rename_reveals_stock(addon: Addon) -> None:
    """A file saved under the name of a stock preset takes its place in the list, which shows that name as written, and a rename gives the place back with the user's values unchanged."""
    name, stock, user = "Teal & Orange", Look(gain=1.25, offset=-0.125), Look(gain=2.5, offset=0.75)
    new_name = "Studio Warm"
    stem, renamed_stem = (str(AddPresetBase.as_filename(written)) for written in (name, new_name))
    preset = Preset(key="look", decoder=msgspec.json.Decoder(Look), stock={name: stock})
    assert [item[1] for item, _, _ in preset.entries(addon)] == [name]
    assert settled(preset.loaded(addon, stem)) == stock

    with ExitStack() as cleanup:
        saved = settled(preset.saved(addon, name, user))
        cleanup.callback(saved.unlink, missing_ok=True)
        refused(preset.saved(addon, f" {name} ", stock), Reason.UNWRITABLE)
        assert msgspec.json.decode(saved.read_bytes(), type=Look) == user
        assert [(item[0], owned) for item, _, owned in preset.entries(addon)] == [(stem, True)]
        assert settled(preset.loaded(addon, stem)) == user

        renamed = settled(preset.renamed(addon, stem, new_name))
        cleanup.callback(renamed.unlink, missing_ok=True)
        assert settled(preset.loaded(addon, stem)) == stock
        assert settled(preset.loaded(addon, renamed_stem)) == user
        assert not saved.exists()
