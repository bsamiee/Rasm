"""Fit an image color chart to its reference and apply the channel mixer."""

from pathlib import Path
from types import MappingProxyType
from typing import Final

from bl_ui.space_image import IMAGE_PT_image_properties
from bl_ui.space_node import NODE_PT_active_node_generic
import bpy
from expression import option
from rasm.editors.resources.icons import Icons

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Answer, Done
from rasm.compositing.effects.inputs import entered, path_key
from rasm.compositing.effects.records import Entry
from rasm.datablocks.rna.structs import context_member
from rasm.editors.elements.panels import Beside, Panel
from rasm.editors.layout.buttons import OperatorButton
from rasm.records.faults import combined, Outcome
from rasm.render_sessions.calibration.charts import Calibrated, ChartCalibration
from rasm.render_sessions.calibration.editing import ChartEditing

from ..catalog import effect_chain
from ..effects.grade.colorimetry import MIXER, Primaries, primaries, REMAP

# --- [VALUES] ---------------------------------------------------------------------------

FLIP: Final = Path("flip.svg")
VERTICAL: Final = Path("flip-vertical.svg")

# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(Empty)
def apply_calibration(call: Call[Empty]) -> Outcome[Answer]:
    """Write calibration into scene primaries."""

    def calibrated(notes: Calibrated, scene: bpy.types.Scene) -> Outcome[Answer]:
        values = {path_key(REMAP): MIXER.item.name, **{path_key(socket): row for socket, row in zip(MIXER.inputs, notes.calibration.color_matrix, strict=True)}}
        existing = option.of_optional(next(primaries.entries(call.identity, scene), None))
        applied = existing.map(lambda entry: entered(call.identity, entry, values).map(lambda _: entry)).default_with(
            lambda: effect_chain.rows.placed(call.identity, scene, primaries, Entry(Primaries()), values=values)
        )
        return applied.map(lambda entry: Done(notes=(*calibration.conditioned(notes.fit), ("INFO", f"Calibrated {entry.name}"))))

    return combined(calibration.fitting(call), context_member(call.context, bpy.types.Scene)).bind(calibrated)


# --- [COMPOSITION] ----------------------------------------------------------------------

calibration: Final = ChartCalibration(charts=ChartEditing(horizontal=FLIP, vertical=VERTICAL), actions=(OperatorButton(target=apply_calibration),))
rows: Final = (
    Icons(turned=MappingProxyType({VERTICAL: FLIP})),
    calibration,
    Panel(section=calibration.section(), at=Beside(IMAGE_PT_image_properties)),
    Panel(section=calibration.node_section(), at=Beside(NODE_PT_active_node_generic)),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["apply_calibration", "rows"]
