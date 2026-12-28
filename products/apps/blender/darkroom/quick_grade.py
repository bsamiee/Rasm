"""Exposure, temperature and contrast of the scene at a glance."""

from collections.abc import Callable
from typing import Final

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Draw
from rasm.compositing.effects.color.exposure import exposure
from rasm.compositing.effects.color.primary import tonal_zones, white_balance
from rasm.compositing.effects.declaration import CompositorEffect, Entry
from rasm.compositing.effects.entries import placed_effects
from rasm.compositing.panels.effect_commands import EffectCommands
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.records.faults import Outcome

from .catalog import effect_chain

# --- [TYPES] ----------------------------------------------------------------------------


class QuickControl(msgspec.Struct, frozen=True, kw_only=True):
    """Control of an effect under a label of its own."""

    label: str
    effect: CompositorEffect
    control: Callable[[Entry], object]

    def held(self, addon: Addon, scene: bpy.types.Scene) -> Option[BpyStruct]:
        """Input of the first effect of the kind in a scene."""
        placed = placed_effects(scene, self.effect, addon.manifest.id)
        return placed[0].input(self.control).to_option() if placed else NOTHING


class QuickControls(msgspec.Struct, frozen=True, kw_only=True):
    """Controls of several effects as sliders, each a button that adds its effect while the scene has none."""

    commands: EffectCommands
    controls: tuple[QuickControl, ...]

    def drawn(self, _addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Reads the effects each redraw."""
        return Ok(self._draw)

    def _draw(self, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon) -> None:
        column = layout.column(align=True)
        column.use_property_split = True
        for scene in context_member(context, bpy.types.Scene).to_option().to_list():
            for control in self.controls:
                match control.held(addon, scene):
                    case Some(value):
                        column.prop(value, "value", text=control.label, slider=True)
                    case _:
                        Button(OperatorCall(self.commands.adding, {"kind": control.effect.kind}), text=f"Add {control.label}", icon="ADD").draw(column, context, addon)


# --- [COMPOSITION] ----------------------------------------------------------------------

quick_grade: Final = QuickControls(
    commands=effect_chain.commands,
    controls=(
        QuickControl(label="Exposure", effect=exposure, control=lambda entry: entry.record.stops),
        QuickControl(label="Temperature", effect=white_balance, control=lambda entry: entry.record.source.temperature),
        QuickControl(label="Contrast", effect=tonal_zones, control=lambda entry: entry.record.contrast),
    ),
)
