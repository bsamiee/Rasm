"""Darkroom chart calibration: a color chart placed over an image or node preview with its flip icons, fitted against its reference, and written into the earliest Primaries entry's channel mixer."""

from pathlib import Path
from types import MappingProxyType
from typing import Final

from bl_ui.space_image import IMAGE_PT_image_properties
from bl_ui.space_node import NODE_PT_active_node_generic
import bpy
from expression import option

from rasm.blender.commands.operators import Answer, Call, Done, Empty, Operator
from rasm.blender.data.rna.paths import rooted
from rasm.blender.render.compositor.effects import Entry
from rasm.blender.render.compositor.inputs import entered, path_key
from rasm.blender.render.review.calibration import Calibrated, ChartCalibration
from rasm.blender.render.review.editing import ChartEditing
from rasm.blender.ui.elements.panels import Beside, Panel
from rasm.blender.ui.layout.rows import OperatorButton
from rasm.blender.ui.resources.icons import Icons
from rasm.records.faults import joined, Outcome

from ..catalog import effect_chain
from ..effects.grade.colorimetry import MIXER, Primaries, primaries, REMAP

# --- [CONSTANTS] ------------------------------------------------------------------------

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

    return joined(calibrated, calibration.fitting(call), rooted(bpy.types.Scene, call.context))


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
