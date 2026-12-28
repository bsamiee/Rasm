"""Darkroom's Image Editor: its readings, proof, comparisons, history, meter and color charts, and the keys that reach them."""

from pathlib import Path
from types import MappingProxyType
from typing import Final

from bl_ui.space_image import IMAGE_HT_header, IMAGE_PT_image_properties
from bl_ui.space_node import NODE_PT_active_node_generic
import bpy
from expression import Option

from rasm.addons.addon import Addon
from rasm.addons.icons import TurnedIcons
from rasm.addons.keymaps import Chord, Keymap
from rasm.addons.menus import Append
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.panels import EditorRegion
from rasm.compositing.color.displays import scene_view
from rasm.compositing.effects.color.exposure import Exposure, exposure, gain
from rasm.datablocks.rna.structs import context_member
from rasm.nodes.interfaces.controls import item_key
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import Depth
from rasm.records.faults import combined, Outcome
from rasm.review.calibration.charts import ChartCalibration
from rasm.review.calibration.editing import ChartEditing
from rasm.review.comparison import ComparisonLayout, EffectComparison
from rasm.review.exposure import AutoExposure
from rasm.review.frames import Frames
from rasm.review.proof import SoftProof
from rasm.review.readings import Scopes
from rasm.review.viewer import HistoryBrowser, hold_original

from .catalog import effect_chain
from .render.export import delivery

# --- [VALUES] ---------------------------------------------------------------------------

FLIP: Final = Path("flip.svg")
VERTICAL: Final = Path("flip-vertical.svg")

# --- [OPERATIONS] -----------------------------------------------------------------------


def formed(addon: Addon, scene: bpy.types.Scene) -> Outcome[DisplayView]:
    """Reads the view the scene's effects end in, or the scene's own."""
    return scene_view(addon, scene, reader=effect_chain.stack_editor.view)


def exposed(addon: Addon, scene: bpy.types.Scene) -> Outcome[DisplayView]:
    """Reads the same view brightened by the scene's Exposure effects, which a picture before effects lacks."""
    return combined(formed(addon, scene), gain(addon, scene)).map(DisplayView.exposed)


def delivered(addon: Addon, scene: bpy.types.Scene) -> Outcome[Option[tuple[str, Depth]]]:
    """Reads the display and depth of the file chosen in the list of deliverables."""
    return delivery.proofed(addon, scene).map(lambda held: held.map(lambda file: (file.display, file.storage.depth)))


# --- [COMPOSITION] ----------------------------------------------------------------------

frames: Final = Frames()
scopes: Final = Scopes(frames=frames)
proof: Final = SoftProof(frames=frames, destination=delivered, follows=(delivery.record.attachment,))
history: Final = HistoryBrowser(icon="SPLIT_VERTICAL", frames=frames, view=exposed, follow_scene=True)
meter: Final = AutoExposure(catalog=effect_chain.catalog, exposure=exposure, stops=item_key(Exposure.stops), gain=gain)
calibration: Final = ChartCalibration(charts=ChartEditing(horizontal=FLIP, vertical=VERTICAL), effects=effect_chain.commands)
comparison: Final = EffectComparison(
    catalog=effect_chain.catalog,
    tiles=effect_chain.tiles,
    looks=effect_chain.stack_editor.looks,
    apply=lambda addon, context, look: context_member(context, bpy.types.Scene).bind(lambda scene: effect_chain.stack_editor.apply_look(addon, scene, look)).map(lambda _: None),
)
declarations: Final = (
    frames,
    scopes,
    proof,
    comparison,
    history,
    hold_original,
    meter,
    TurnedIcons(turns=MappingProxyType({VERTICAL: FLIP})),
    calibration,
    calibration.panel.placed(EditorRegion.of(IMAGE_PT_image_properties)),
    calibration.node_panel.placed(EditorRegion.of(NODE_PT_active_node_generic)),
    Append(target=IMAGE_HT_header, items=history.compare.header),
    Keymap(
        "Image",
        (
            (Chord(type="BACK_SLASH", value="PRESS"), hold_original),
            (Chord(type="Y"), OperatorCall(history.compare.showing, {"mode": ComparisonLayout.SIDE_BY_SIDE.name})),
            (Chord(type="Y", shift=1), OperatorCall(history.compare.showing, {"mode": ComparisonLayout.VERTICAL_WIPE.name})),
            (Chord(type="W"), OperatorCall(history.compare.showing, {"mode": ComparisonLayout.HORIZONTAL_WIPE.name})),
            (Chord(type="Y", alt=1), OperatorCall(history.compare.showing, {"mode": ComparisonLayout.OFF.name})),
            (Chord(type="W", alt=1), history.compare.mirroring),
            (Chord(type="RET"), history.compare.swapping),
            (Chord(type="L", alt=1, shift=1), comparison.by_look.opening),
            (Chord(type="T", alt=1, shift=1), comparison.by_value.opening),
        ),
    ),
)
