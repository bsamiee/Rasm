"""Darkroom's exposure meter: its commands, its picking tool and its settings."""

from functools import partial
from typing import Final

import bpy
from expression import Ok, option, Some

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.placements import Placement
from rasm.addons.commands.results import Answer, Done
from rasm.addons.input.keymaps import Button, Chord
from rasm.datablocks.rna.conditions import JobRunning
from rasm.datablocks.rna.structs import context_member
from rasm.editors.image_editor.quads import PickPoint, rectangle_picker
from rasm.editors.interface.tools import Tool, Toolbar
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.rows import Layout
from rasm.editors.layout.sections import Section
from rasm.editors.layout.stores import Store
from rasm.editors.layout.text import Label
from rasm.editors.rectangles import Rect
from rasm.nodes.interfaces.records import item_key
from rasm.records.faults import Fault, Outcome, Reason
from rasm.render_sessions.editors.viewers import READ

from ..catalog import effect_chain
from ..effects.grade.exposure import Exposure, exposure, gain
from .viewport_exposure import AutoExposure

# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(Empty, condition=Some(~JobRunning(kind="RENDER")), options=frozenset())
def meter_exposure(call: Call[Empty]) -> Outcome[Answer]:
    """Set the Exposure effect so the metered picture averages middle gray."""

    def metered(scene: bpy.types.Scene) -> Outcome[None]:
        return (
            option
            .of_optional(next(exposure.entries(call.identity, scene), None))
            .to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=exposure.title))
            .bind(lambda entry: READ.entering(call.identity, scene, entry, auto_exposure.consumed))
        )

    return context_member(call.context, bpy.types.Scene).bind(metered).map(lambda _: Done(notes=(("INFO", "Metering the picture before its exposure"),)))


def pick_meter_region(call: Call[PickPoint], box: Rect) -> Outcome[Answer]:
    """Meter the pixels you click on."""
    return (
        context_member(call.context, bpy.types.Scene)
        .bind(partial(AutoExposure.attachment.read, call.identity))
        .bind(lambda metering: metering.framed(box))
        .map(lambda _: Done(notes=(("INFO", "Metering the picked region"),)))
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

auto_exposure: Final = AutoExposure(rows=effect_chain.rows, exposure=exposure, stops=item_key(Exposure.stops), gain=gain)
meter_pick: Final = rectangle_picker("CROSSHAIR", PickPoint, pick_meter_region)
meter: Final = Section(
    key=AutoExposure.attachment.key,
    title=Some("Exposure Meter"),
    rows=(
        OperatorButton(target=meter_exposure, keywords={"text": "Meter Exposure"}),
        OperatorButton(target=meter_pick, keywords={"text": "Pick Region"}, icon=Some("EYEDROPPER")),
        Layout(builder=Some(lambda identity: Ok((Label(text=partial(auto_exposure.readout, identity)),)))),
    ),
    store=Some(Store(attachment=AutoExposure.attachment)),
)
rows: Final = (
    auto_exposure,
    meter_exposure,
    Toolbar(
        space="IMAGE_EDITOR",
        mode="VIEW",
        tools=(Tool(key="meter", operator=meter_pick, icon="ops.generic.select_box", bindings=((Chord(type=Button.SELECT), Placement(meter_pick)),)),),
        separator=True,
    ),
)
