"""Darkroom chart calibration: a color chart placed over an image or node preview with its flip icons, fitted against its reference, and written into the earliest Primaries entry's channel mixer."""

from pathlib import Path
from types import MappingProxyType
from typing import Final

from bl_ui.space_image import IMAGE_PT_image_properties
from bl_ui.space_node import NODE_PT_active_node_generic
import bpy

from rasm.blender.commands import Answer, Call, Done, Empty, Operator
from rasm.blender.data import rooted
from rasm.blender.render import ChartCalibration, ChartEditing, entered, path_key
from rasm.blender.ui import Beside, Icons, OperatorButton, Panel
from rasm.records import joined, Outcome

from ..catalog import chain
from ..effects.grade.colorimetry import MIXER, Primaries, REMAP

# --- [CONSTANTS] ------------------------------------------------------------------------

_FLIP: Final = Path("flip.svg")
_VERTICAL: Final = Path("flip-vertical.svg")

# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(Empty)
def apply_calibration(call: Call[Empty]) -> Outcome[Answer]:
    """Write calibration into scene primaries."""

    def mixed(entry: bpy.types.SceneCompositorEffect, rows: tuple[tuple[float, float, float], ...]) -> Outcome[bool]:
        return entered(call.identity, entry, {path_key(REMAP): MIXER.item.name, **{path_key(socket): row for socket, row in zip(MIXER.inputs, rows)}})

    return joined(
        lambda notes, scene: chain.assigned(call.identity, scene, Primaries()).bind(
            lambda entry: mixed(entry, notes.calibration.color_matrix).map(lambda _: Done(notes=(*_calibration.conditioned(notes.fit), ("INFO", f"Calibrated {entry.name}"))))
        ),
        _calibration.fitting(call),
        rooted(bpy.types.Scene, call.context),
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

_calibration: Final = ChartCalibration(charts=ChartEditing(horizontal=_FLIP, vertical=_VERTICAL), actions=(OperatorButton(target=apply_calibration),))
rows: Final = (
    Icons(turned=MappingProxyType({_VERTICAL: _FLIP})),
    _calibration,
    Panel(section=_calibration.section(), at=Beside(IMAGE_PT_image_properties)),
    Panel(section=_calibration.node_section(), at=Beside(NODE_PT_active_node_generic)),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["rows"]
