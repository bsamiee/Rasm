"""Fit an image color chart to its reference and apply the channel mixer."""

from pathlib import Path
from types import MappingProxyType
from typing import Final

from bl_ui.space_image import IMAGE_PT_image_properties
from bl_ui.space_node import NODE_PT_active_node_generic
import bpy
from expression import Ok

from rasm.addons.icons import TurnedIcons
from rasm.addons.layout.buttons import Button
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.panels import EditorRegion
from rasm.compositing.effects.color.primary import channel_mixer, ChannelMixer
from rasm.datablocks.rna.structs import context_member
from rasm.records.faults import combined, Outcome
from rasm.review.calibration.charts import Calibrated, ChartCalibration
from rasm.review.calibration.editing import ChartEditing

from ..catalog import effect_chain

# --- [VALUES] ---------------------------------------------------------------------------

FLIP: Final = Path("flip.svg")
VERTICAL: Final = Path("flip-vertical.svg")

# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of()
def apply_calibration(call: Call) -> Outcome[OperatorResult]:
    """Correct the picture by the chart, with a Channel Mixer."""

    def calibrated(notes: Calibrated, scene: bpy.types.Scene) -> Outcome[OperatorResult]:
        red, green, blue = notes.calibration.color_matrix
        corrected = effect_chain.commands.on(call.addon, scene).change(channel_mixer, lambda _: Ok(ChannelMixer(red=red, green=green, blue=blue)))
        return corrected.map(lambda held: Finished(reports=(*calibration.conditioned(notes.fit), ("INFO", f"Calibrated {held.owner.name}"))))

    return combined(calibration.fitting(call), context_member(call.context, bpy.types.Scene)).bind(calibrated)


# --- [COMPOSITION] ----------------------------------------------------------------------

calibration: Final = ChartCalibration(charts=ChartEditing(horizontal=FLIP, vertical=VERTICAL), actions=(Button(apply_calibration),))
declarations: Final = (
    TurnedIcons(turns=MappingProxyType({VERTICAL: FLIP})),
    calibration,
    calibration.panel.placed(EditorRegion.of(IMAGE_PT_image_properties)),
    calibration.node_panel.placed(EditorRegion.of(NODE_PT_active_node_generic)),
)
