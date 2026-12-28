"""Show the picture an Image Editor holds as it was before effects or view settings."""

from collections.abc import Callable
from functools import partial
from types import MappingProxyType
from typing import Final, TYPE_CHECKING

import bpy
from expression import Error, Ok, Option, Some
from expression.collections import seq
from rasm.image_data.color.views import NO_LOOK

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Answer, Done
from rasm.addons.input.gestures import Travel
from rasm.addons.input.modal import Modal
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.conditions import Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import assigned, written
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.screens.areas import AreaRef, EditorArea
from rasm.records.faults import combined, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

IMAGE_SPACE: Final = Equals(descriptor=Descriptor(root=bpy.types.SpaceImageEditor, prop=bpy.types.Space.bl_rna.properties["type"]), accepted=("IMAGE_EDITOR",))
NEUTRAL_VIEW: Final = MappingProxyType[RnaPath, Value]({
    ("view_settings", key): value for key, value in (("look", NO_LOOK), ("exposure", 0.0), ("gamma", 1.0), ("use_white_balance", False), ("use_curve_mapping", False))
})
VIEW_DESCRIPTORS: Final = tuple(Descriptor.of(bpy.types.Scene, path, bpy.types.Property) for path in NEUTRAL_VIEW)

# --- [TYPES] ----------------------------------------------------------------------------

type Restore = Callable[[], Outcome[None]]
type Original = tuple[Restore, bool]


# --- [OPERATIONS] -----------------------------------------------------------------------


def restore_stage(ref: Option[AreaRef], address: int, stage: "rna_enums.SpaceImageRenderStageItems") -> Outcome[None]:
    """Restores the editor that owned the render stage, including an inactive space."""

    def reapply(live: EditorArea) -> Outcome[None]:
        editor = next((space for space in live.area.spaces if space.as_pointer() == address), None)
        return written(editor, ("render_stage",), stage).map(lambda _: live.area.tag_redraw()) if isinstance(editor, bpy.types.SpaceImageEditor) else Ok(None)

    return ref.bind(AreaRef.resolve).map(reapply).default_value(Ok(None))


def restore_view(ref: Option[AreaRef], scene: IdReference[bpy.types.Scene], prior: Snapshot) -> Outcome[None]:
    """Restores the captured view settings and redraws the originating region."""
    return scene.resolve().bind(lambda owner: prior.apply(owner).outcome).map(lambda _: seq.iter(lambda live: live.area.tag_redraw())(ref.bind(AreaRef.resolve).to_list()))


def begin_original(context: bpy.types.Context, travel: Travel) -> Outcome[Original]:
    """Shows the view layer of a render, or an image without look, exposure, gamma, white balance or curves."""

    def entered(at: EditorArea, space: bpy.types.SpaceImageEditor) -> Outcome[Original]:
        ref = at.ref

        def redraw(release: Restore) -> Original:
            at.area.tag_redraw()
            return release, travel.type == "BACK_SLASH"

        if (space.is_render_viewer or space.has_render_stages) and not space.is_property_readonly("render_stage"):
            restore = partial(restore_stage, ref, space.as_pointer(), space.render_stage)
            return written(space, ("render_stage",), "LAYERS").map(lambda _: redraw(restore))
        if space.image is None:
            return Error(Fault.of(Reason.ABSENT, space, member="image"))

        def neutralized(scene: bpy.types.Scene, prior: Snapshot) -> Outcome[Original]:
            restore = partial(restore_view, ref, IdReference.of(scene), prior)
            return assigned(scene, NEUTRAL_VIEW).map(lambda _: redraw(restore)).map_error(lambda faults: (faults[0], *faults[1:], *restore().swap().default_value(())))

        def capture(scene: bpy.types.Scene) -> Outcome[Original]:
            return Snapshot.capture(scene, Some(VIEW_DESCRIPTORS), inactive=True).bind(partial(neutralized, scene))

        return context_member(context, bpy.types.Scene).bind(capture)

    return combined(EditorArea.current(context), context_member(context, bpy.types.SpaceImageEditor)).bind(entered)


def handle_original(_context: bpy.types.Context, state: Original, event: bpy.types.Event) -> Outcome[tuple[Original, "rna_enums.OperatorReturnItems"]]:
    """Ends a keyboard hold on release and a button preview on the next click."""
    match state[1], event.type, event.value:
        case (True, "BACK_SLASH", "RELEASE") | (False, "LEFTMOUSE" | "RET", "PRESS"):
            return Ok((state, "FINISHED"))
        case (_, "ESC" | "RIGHTMOUSE", "PRESS") | (_, "WINDOW_DEACTIVATE", _):
            return Ok((state, "CANCELLED"))
        case _:
            return Ok((state, "PASS_THROUGH"))


@Operator.of(Empty, condition=Some(IMAGE_SPACE), options=frozenset(), invoke=Some(Modal(begin=begin_original, event=Some(handle_original), release=Some(lambda state: state[0]()))))
def hold_original(_call: Call[Empty]) -> Outcome[Answer]:
    """Show the picture before effects until you click, or while you hold Backslash."""
    return Ok(Done())
