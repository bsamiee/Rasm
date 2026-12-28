"""Exposure, temperature and contrast of the scene at a glance."""

from typing import Final

import bpy
from expression import Ok, Option, option, Some
import msgspec
import numpy

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Draw
from rasm.compositing.effects.color.exposure import Exposure, exposure
from rasm.compositing.effects.color.tonal_zones import tonal_zones, TonalZones
from rasm.compositing.effects.color.white_balance import White, white_balance, WhiteBalance
from rasm.compositing.effects.inputs import entry_input, entry_value
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.registration import SceneEffects
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.nodes.interfaces.controls import item_key
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier

from .catalog import effect_chain

# --- [TYPES] ----------------------------------------------------------------------------


class QuickControl(msgspec.Struct, frozen=True, kw_only=True):
    """Control of an effect under a label of its own."""

    label: str
    effect: CompositorEffect
    key: Identifier

    def held(self, addon: Addon, scene: bpy.types.Scene) -> Option[BpyStruct]:
        """Input of the first entry of the effect in a scene."""
        return option.of_optional(next(self.effect.entries(addon, scene), None)).bind(lambda entry: entry_input(addon, entry, self.key).to_option())

    def changed(self, addon: Addon, scene: bpy.types.Scene) -> bool:
        """Whether the first entry of the effect in a scene holds another value than the effect starts with, false without one."""
        start = None if self.effect.default is None else self.effect.values(self.effect.default).get(self.key)
        held = option.of_optional(next(self.effect.entries(addon, scene), None)).bind(lambda entry: entry_value(addon, entry, self.key).to_option())
        return held.map(lambda value: bool(numpy.any(numpy.asarray(value, numpy.float32) != numpy.asarray(start, numpy.float32)))).default_value(value=False)


class QuickControls(msgspec.Struct, frozen=True, kw_only=True):
    """Controls of several effects as sliders, each a button that adds its effect while the scene has none."""

    rows: SceneEffects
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
                        Button(OperatorCall(self.rows.commands.adding, {"kind": control.effect.kind}), text=f"Add {control.label}", icon="ADD").draw(column, context, addon)


# --- [COMPOSITION] ----------------------------------------------------------------------

quick_grade: Final = QuickControls(
    rows=effect_chain.rows,
    controls=(
        QuickControl(label="Exposure", effect=exposure, key=item_key(Exposure.stops)),
        QuickControl(label="Temperature", effect=white_balance, key=item_key(WhiteBalance.source, White.temperature)),
        QuickControl(label="Contrast", effect=tonal_zones, key=item_key(TonalZones.contrast)),
    ),
)
