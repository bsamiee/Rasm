"""Darkroom's exposure meter: its commands, its picking tool and its settings."""

from functools import partial
from typing import Final

import bpy
from expression import option

from rasm.addons.keymaps import Chord, MouseButton
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.forms import Form
from rasm.addons.layout.items import Label
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.rectangles import Rect
from rasm.addons.screens.quads import PickPoint, rectangle_picker
from rasm.addons.tools import Tool, Toolbar
from rasm.compositing.effects.color.exposure import Exposure, exposure, gain
from rasm.compositing.effects.entries import placed_effects
from rasm.compositing.panels.viewers import READ
from rasm.datablocks.rna.conditions import JobRunning
from rasm.datablocks.rna.structs import context_member
from rasm.nodes.interfaces.controls import item_key
from rasm.records.faults import Fault, Outcome, Reason
from rasm.review.exposure import AutoExposure

from ..catalog import effect_chain

# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(condition=~JobRunning(kind="RENDER"), options=frozenset())
def meter_exposure(call: Call) -> Outcome[OperatorResult]:
    """Set the Exposure effect so the metered picture averages middle gray."""

    def metered(scene: bpy.types.Scene) -> Outcome[None]:
        return (
            option
            .of_optional(next(iter(placed_effects(scene, exposure, call.addon.manifest.id)), None))
            .to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=exposure.title))
            .bind(lambda held: READ.entering(call.addon, scene, held.owner.name, auto_exposure.consumed))
        )

    return context_member(call.context, bpy.types.Scene).bind(metered).map(lambda _: Finished(reports=(("INFO", "Metering the picture before its exposure"),)))


def pick_meter_region(call: Call[PickPoint], box: Rect) -> Outcome[OperatorResult]:
    """Meter the pixels you click on."""
    return (
        context_member(call.context, bpy.types.Scene)
        .bind(partial(AutoExposure.attachment.read, call.addon))
        .bind(lambda metering: metering.framed(box))
        .map(lambda _: Finished(reports=(("INFO", "Metering the picked region"),)))
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

auto_exposure: Final = AutoExposure(catalog=effect_chain.catalog, exposure=exposure, stops=item_key(Exposure.stops), gain=gain)
meter_pick: Final = rectangle_picker("CROSSHAIR", PickPoint, pick_meter_region)
meter: Final = Panel(
    key=AutoExposure.attachment.key,
    title="Exposure Meter",
    items=(Button(meter_exposure, text="Meter Exposure"), Button(meter_pick, text="Pick Region", icon="EYEDROPPER"), Label(auto_exposure.readout), Form(AutoExposure.attachment)),
    default_closed=True,
)
declarations: Final = (
    auto_exposure,
    meter_exposure,
    Toolbar(
        space="IMAGE_EDITOR", mode="VIEW", tools=(Tool(key="meter", operator=meter_pick, icon="ops.generic.select_box", bindings=((Chord(type=MouseButton.SELECT), meter_pick),)),), separator=True
    ),
)
