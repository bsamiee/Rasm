"""Writes a changed setting queues for the main loop."""

from contextlib import ExitStack
from typing import Annotated

import bpy
from expression import Ok, Option, Some

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.registration.declarations import Registration
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.definitions import reconciling
from rasm.blender_host.plugin import Extension
from rasm.blender_host.windows import Window
from rasm.datablocks.ids.references import IdReference
from rasm.records.faults import Outcome
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


class Exposure(bpy.types.PropertyGroup):
    """Setting whose change is applied on the next pass of the main loop."""

    gain: Annotated[float, bpy.props.FloatProperty()]


# --- [TESTS] ----------------------------------------------------------------------------


def test_setting_applies_after_its_editor_changed(extension: Extension, window: Window, scene: bpy.types.Scene) -> None:
    """A write waits for as long as Blender renders, and runs though the editor its setting was changed in is another by then."""
    applied: list[str] = []

    def write(handle: IdReference[bpy.types.Scene], _addon: Addon) -> Outcome[Option[str]]:
        applied.append(settled(handle.resolve()).name)
        return Ok(Some("Apply exposure"))

    exposure = Attachment(key="exposure", form=Exposure, owner=bpy.types.Scene, update=reconciling(bpy.types.Scene, write))
    area, region = window.area()
    with ExitStack() as cleanup, Registration(extension.package, (exposure,), log=Telemetry).opened() as enabled:
        settings = settled(exposure.read(settled(enabled), scene))
        with bpy.context.temp_override(window=window.native, area=area, region=region):
            settings.gain = 1.5
        cleanup.callback(setattr, area, "ui_type", area.ui_type)
        area.ui_type = "TEXT_EDITOR"
        window.until(lambda: applied == [scene.name], describe=lambda: applied)
