"""Fit an image color chart to its reference and apply the channel mixer."""

from pathlib import Path
from types import MappingProxyType
from typing import Final

from bl_ui.space_image import IMAGE_PT_image_properties
from bl_ui.space_node import NODE_PT_active_node_generic
import bpy

from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.datablocks.rna.structs import context_member
from rasm.editors.elements.panels import Beside, Panel
from rasm.editors.icons import TurnedIcons
from rasm.editors.layout.buttons import OperatorButton
from rasm.records.faults import combined, Outcome
from rasm.review.calibration.charts import Calibrated, ChartCalibration
from rasm.review.calibration.editing import ChartEditing

from ..catalog import effect_chain
from ..effects.grade.channel_mixer import ChannelMixer

# --- [VALUES] ---------------------------------------------------------------------------

FLIP: Final = Path("flip.svg")
VERTICAL: Final = Path("flip-vertical.svg")

# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of()
def apply_calibration(call: Call) -> Outcome[OperatorResult]:
    """Correct the picture by the chart, with a Channel Mixer."""

    def calibrated(notes: Calibrated, scene: bpy.types.Scene) -> Outcome[OperatorResult]:
        red, green, blue = notes.calibration.color_matrix
        return effect_chain.rows.assigned(call.addon, scene, ChannelMixer(red=red, green=green, blue=blue)).map(
            lambda entry: Finished(reports=(*calibration.conditioned(notes.fit), ("INFO", f"Calibrated {entry.name}")))
        )

    return combined(calibration.fitting(call), context_member(call.context, bpy.types.Scene)).bind(calibrated)


# --- [COMPOSITION] ----------------------------------------------------------------------

calibration: Final = ChartCalibration(charts=ChartEditing(horizontal=FLIP, vertical=VERTICAL), actions=(OperatorButton(target=apply_calibration),))
declarations: Final = (
    TurnedIcons(turns=MappingProxyType({VERTICAL: FLIP})),
    calibration,
    Panel(section=calibration.section(), at=Beside(IMAGE_PT_image_properties)),
    Panel(section=calibration.node_section(), at=Beside(NODE_PT_active_node_generic)),
)
