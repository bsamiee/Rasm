"""Exposure, temperature and contrast of the scene at a glance."""

from functools import partial
from typing import Final

import bpy
from expression import Option, option, Some
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.operators.calls import OperatorCall
from rasm.compositing.effects.inputs import entry_input
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.registration import SceneEffects
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.rows import RowDraw
from rasm.nodes.interfaces.records import item_key
from rasm.records.faults import accumulated, Outcome
from rasm.records.fields import Identifier

from .catalog import effect_chain
from .effects.grade.exposure import Exposure, exposure
from .effects.grade.tonal_zones import tonal_zones, TonalZones
from .effects.grade.white_balance import White, white_balance, WhiteBalance

# --- [TYPES] ----------------------------------------------------------------------------


class QuickControl(msgspec.Struct, frozen=True, kw_only=True):
    """Control of an effect under a label of its own."""

    label: str
    effect: CompositorEffect
    key: Identifier

    def held(self, addon: Addon, scene: bpy.types.Scene) -> Option[BpyStruct]:
        """Input of the first entry of the effect in a scene."""
        return option.of_optional(next(self.effect.entries(addon, scene), None)).bind(lambda entry: entry_input(addon, entry, self.key).to_option())


class QuickControls(msgspec.Struct, frozen=True, kw_only=True):
    """Controls of several effects as sliders, each a button that adds its effect while the scene has none."""

    rows: SceneEffects
    controls: tuple[QuickControl, ...]

    def drawn(self, addon: Addon, /) -> Outcome[RowDraw]:
        """Realizes the sliders and the buttons."""

        def draw(adding: tuple[RowDraw, ...], layout: bpy.types.UILayout, holder: BpyStruct, context: bpy.types.Context) -> None:
            column = layout.column(align=True)
            column.use_property_split = True
            for scene in context_member(context, bpy.types.Scene).to_option().to_list():
                for control, add in zip(self.controls, adding, strict=True):
                    match control.held(addon, scene):
                        case Some(value):
                            column.prop(value, "value", text=control.label, slider=True)
                        case _:
                            add(column, holder, context)

        buttons = (
            OperatorButton(target=OperatorCall(self.rows.commands.adding, {"kind": control.effect.kind}), keywords={"text": f"Add {control.label}"}, icon=Some("ADD")).drawn(addon)
            for control in self.controls
        )
        return accumulated(buttons).map(lambda adding: partial(draw, adding))


# --- [COMPOSITION] ----------------------------------------------------------------------

quick_grade: Final = QuickControls(
    rows=effect_chain.rows,
    controls=(
        QuickControl(label="Exposure", effect=exposure, key=item_key(Exposure.stops)),
        QuickControl(label="Temperature", effect=white_balance, key=item_key(WhiteBalance.source, White.temperature)),
        QuickControl(label="Contrast", effect=tonal_zones, key=item_key(TonalZones.contrast)),
    ),
)
