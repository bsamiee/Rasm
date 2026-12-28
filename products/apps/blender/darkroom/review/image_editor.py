"""Darkroom's Image Editor: its readings, proof, comparisons and history, and the keys that reach them."""

from typing import Final

from bl_ui.space_image import IMAGE_HT_header
import bpy

from rasm.addons.commands.placements import Placement
from rasm.addons.input.keymaps import Chord, Keymap
from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.color.displays import scene_view
from rasm.editors.elements.menus import Append
from rasm.editors.image_editor.comparison import ComparisonLayout
from rasm.rasters.color.viewing import DisplayView
from rasm.records.faults import combined, Outcome
from rasm.render_sessions.review.viewer import HistoryBrowser

from ..catalog import effect_chain
from ..effects.grade.exposure import gain
from .comparison import EffectComparison
from .frames import Frames
from .proof import SoftProof
from .scopes import Scopes
from .viewer import hold_original

# --- [OPERATIONS] -----------------------------------------------------------------------


def formed(identity: Identity, scene: bpy.types.Scene) -> Outcome[DisplayView]:
    """Reads the view the scene's effects end in, or the scene's own."""
    return scene_view(identity, scene, reader=effect_chain.stack_editor.view)


def exposed(identity: Identity, scene: bpy.types.Scene) -> Outcome[DisplayView]:
    """Reads the same view brightened by the scene's Exposure effects, which a picture before effects lacks."""
    return combined(formed(identity, scene), gain(identity, scene)).map(DisplayView.exposed)


# --- [COMPOSITION] ----------------------------------------------------------------------

frames: Final = Frames(view=formed)
scopes: Final = Scopes(frames=frames)
proof: Final = SoftProof(frames=frames)
history: Final = HistoryBrowser(icon="SPLIT_VERTICAL", view=exposed)
comparison: Final = EffectComparison(
    rows=effect_chain.rows,
    tiles=effect_chain.tiles,
    looks=effect_chain.stack_editor.looks,
    apply=lambda identity, context, look: effect_chain.stack_editor.applied_look(identity, context, look, 100).map(lambda _: None),
)
rows: Final = (
    frames,
    scopes,
    proof,
    comparison,
    history,
    hold_original,
    Append(target=IMAGE_HT_header, rows=history.compare.header),
    Keymap(
        keymap="Image",
        bindings=(
            (Chord(type="BACK_SLASH", value="PRESS"), Placement(hold_original)),
            (Chord(type="Y"), Placement(history.compare.showing, {"mode": ComparisonLayout.SIDE_BY_SIDE.name})),
            (Chord(type="Y", shift=1), Placement(history.compare.showing, {"mode": ComparisonLayout.VERTICAL_WIPE.name})),
            (Chord(type="W"), Placement(history.compare.showing, {"mode": ComparisonLayout.HORIZONTAL_WIPE.name})),
            (Chord(type="Y", alt=1), Placement(history.compare.showing, {"mode": ComparisonLayout.OFF.name})),
            (Chord(type="W", alt=1), Placement(history.compare.mirroring)),
            (Chord(type="RET"), Placement(history.compare.swapping)),
            (Chord(type="L", alt=1, shift=1), Placement(comparison.by_look.opening)),
            (Chord(type="T", alt=1, shift=1), Placement(comparison.by_value.opening)),
        ),
    ),
)
