"""Which Image Editor shows what, where its image sits, and masks drawn over it."""

from functools import partial
from typing import Final, Literal, TYPE_CHECKING

import bpy
from expression import Ok, Option, option, try_downcast
import gpu
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Answer, Done
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.conditions import Condition, Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import context_member, rna_definition
from rasm.datablocks.rna.values import Value
from rasm.editors.drawing.canvas import Canvas
from rasm.editors.drawing.textures import uploaded
from rasm.editors.elements.panels import Beside, Sidebar
from rasm.editors.rectangles import Rect
from rasm.editors.screens.areas import AreaQuery, EditorArea, view_rect
from rasm.editors.screens.arrangements import Arrangement, EditorState
from rasm.editors.theme import Color
from rasm.records.faults import combined, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

_IMAGE_SURFACE: Final = Equals(descriptor=Descriptor.of(bpy.types.Area, ("ui_type",), bpy.types.EnumProperty), accepted=("IMAGE_EDITOR", "RENDER_VIEWER"))
RENDER_VIEWER: Final[Condition] = Equals(descriptor=Descriptor(root=bpy.types.SpaceImageEditor, prop=rna_definition(bpy.types.SpaceImageEditor).properties["is_render_viewer"]), accepted=(True,))

# --- [TYPES] ----------------------------------------------------------------------------


class RenderView(msgspec.Struct, frozen=True, kw_only=True):
    """Command opening the scene's render with its sidebar at a tab, at a render stage, compositor output and slot when given."""

    at: Beside | Sidebar
    stage: "rna_enums.SpaceImageRenderStageItems | None" = None
    compositor: Literal["OUTPUT", "ACTIVE_VIEWER"] | None = None
    slot: str | None = None

    @property
    def command(self) -> Operator[Empty]:
        """Operator opening the render."""
        return Operator(options=frozenset(), form=Empty, run=self.show_render_view)

    def show_render_view(self, call: Call[Empty]) -> Outcome[Answer]:
        """Opens the render view and its sidebar tab, applying the declared display settings."""
        category = self.at.members().get("bl_category")
        tabbed = EditorState.of(bpy.types.Region, {("active_panel_category",): category}, "UI").map(lambda state: (state,)) if isinstance(category, str) else Ok(())
        chosen = (("render_stage", self.stage), ("render_display_compositor", self.compositor), ("render_slot", self.slot))
        settings: dict[RnaPath, Value] = {("show_region_ui",): True, **{(name,): value for name, value in chosen if value is not None}}

        def queued(at: EditorArea, sidebar: EditorState, tab: tuple[EditorState, ...]) -> Outcome[None]:
            return call.identity.scheduler.queued(Arrangement(at=at, steps=(sidebar, *tab)))

        return combined(reveal_render(call.context), EditorState.of(bpy.types.SpaceImageEditor, settings), tabbed).bind(queued).map(lambda _: Done())

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns the command."""
        return (self.command,)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [EDITORS]


def image_shown(*kinds: str) -> Condition:
    """Holds while an Image Editor shows an image of one of these types. A Render Viewer counts as showing a render."""
    matching = Equals(descriptor=Descriptor(root=bpy.types.SpaceImageEditor, owner=("image",), prop=rna_definition(bpy.types.Image).properties["type"]), accepted=kinds)
    return RENDER_VIEWER | matching if "RENDER_RESULT" in kinds else matching


def image_editors(shows: Condition | None = None, /) -> AreaQuery:
    """Queries Image Editors and Render Viewers, UV Editors left out, while a condition holds."""
    return AreaQuery(space=bpy.types.SpaceImageEditor, shows=_IMAGE_SURFACE if shows is None else _IMAGE_SURFACE & shows)


def reveal_render(context: bpy.types.Context) -> Outcome[EditorArea]:
    """Returns the largest editor showing the context scene's render, opening one where the user's Render Display preference puts it when there is none."""
    scene = context.scene

    def follows(at: EditorArea) -> bool:
        match at.area.spaces.active:
            case bpy.types.SpaceImageEditor(is_render_viewer=True, render_scene=bpy.types.Scene() as selected):
                return selected == scene
            case _:
                return at.window.scene == scene

    def found() -> Outcome[EditorArea]:
        return image_editors(RENDER_SHOWN).largest(where=follows).map_error(lambda _: Fault.of(Reason.ABSENT, scene, member="render viewer"))

    return found().or_else_with(
        lambda missed: (
            context_member(context, bpy.types.Window)
            .filter_with(lambda window: not window.screen.is_temporary, lambda _: missed)
            .bind(lambda _: call_operator(bpy.ops.render.view_show, {}, context="INVOKE_DEFAULT"))
            .bind(lambda _: found())
        )
    )


# --- [IMAGES]


def shown_image(space: bpy.types.Space | None, scene: bpy.types.Scene | None = None, /) -> Option[bpy.types.Image]:
    """Returns the image an Image Editor shows, Nothing for another editor or, given a scene, for a Render Viewer following another one."""
    return (
        option
        .of_optional(try_downcast(bpy.types.SpaceImageEditor, space))
        .filter(lambda editor: scene is None or not editor.is_render_viewer or editor.render_scene == scene)
        .bind(lambda editor: option.of_optional(editor.image))
    )


def image_rect(region: bpy.types.Region) -> Rect:
    """Returns where an Image Editor region shows its image, in region pixels, empty before its first draw."""
    return view_rect(region, Rect(0.0, 0.0, 1.0, 1.0)).default_value(Rect(0.0, 0.0, 0.0, 0.0))


def image_aspect(context: bpy.types.Context) -> Outcome[float]:
    """Returns the width of the shown image over its height, pixel aspect included, for renders too, whose size Blender leaves at zero."""
    return (
        shown_image(context.space_data)
        .to_result_with(partial(Fault.of, Reason.ABSENT, context.area, member="image"))
        .bind(lambda _: EditorArea.current(context))
        .bind(EditorArea.region_of)
        .map(image_rect)
        .filter_with(lambda frame: frame.height > 0.0, lambda frame: Fault.of(Reason.ABSENT, frame, member="displayed image frame"))
        .map(lambda frame: frame.width / frame.height)
    )


# --- [MASKS]


def mask_texture(plane: NDArray[numpy.float32]) -> Outcome[gpu.types.GPUTexture]:
    """Uploads rows of coverage from 0 to 1, top row first, for `draw_masks` to tint."""
    return uploaded(numpy.broadcast_to(plane[..., None], (*plane.shape, 4)))


def draw_masks(masks: tuple[tuple[gpu.types.GPUTexture, Color], ...], canvas: Canvas, /) -> None:
    """Draws each mask in its color over the shown image, in an overlay with draw type `POST_VIEW`."""
    match canvas.space:
        case bpy.types.SpaceImageEditor(zoom=zoom):
            for texture, (red, green, blue, alpha) in masks:
                texture.filter_mode(min(zoom) < 1.0)
                canvas.image(texture, Rect(0.0, 0.0, 1.0, 1.0), tint=(red * alpha, green * alpha, blue * alpha, alpha))
        case _:
            return


# --- [COMPOSITION] ----------------------------------------------------------------------

RENDER_SHOWN: Final[Condition] = image_shown("RENDER_RESULT")

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RENDER_SHOWN", "RENDER_VIEWER", "RenderView", "draw_masks", "image_aspect", "image_editors", "image_rect", "image_shown", "mask_texture", "reveal_render", "shown_image"]
