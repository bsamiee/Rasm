"""Image editor framing, render views, and overlays."""

from collections.abc import Callable
from functools import partial
from math import isfinite
from typing import Final, Literal, TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, option, Some
import gpu
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Answer, Done
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.datablocks.operators import called
from rasm.datablocks.rna.conditions import Condition, Setting
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import rna_definition, RnaPath, rooted
from rasm.datablocks.rna.values import Value
from rasm.editors.drawing.canvas import Canvas, DrawType
from rasm.editors.drawing.handlers import Overlay, Refresh
from rasm.editors.drawing.rectangles import Rect
from rasm.editors.elements.panels import Beside, Sidebar
from rasm.editors.images.render_viewer import editor_image
from rasm.editors.resources.textures import Texture, uploaded
from rasm.editors.resources.theme import Color, Metrics
from rasm.editors.screens.areas import AreaQuery, Located, region_in
from rasm.editors.screens.arrangements import Arrangement, EditorState
from rasm.records.faults import Fault, joined, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


# --- [CONSTANTS] ------------------------------------------------------------------------

HANDLE: Final = 0.2

# --- [MODELS] ---------------------------------------------------------------------------


class RenderView(msgspec.Struct, frozen=True, kw_only=True):
    """Render Viewer placement with optional render stage, compositor mode, and slot."""

    at: Beside | Sidebar
    stage: "Option[rna_enums.SpaceImageRenderStageItems]" = NOTHING
    compositor: Option[Literal["OUTPUT", "ACTIVE_VIEWER"]] = NOTHING
    slot: Option[str] = NOTHING

    @property
    def command(self) -> Operator[Empty]:
        """Command revealing the view at the placement's tab."""
        return Operator(options=frozenset(), form=Empty, run=self.show_render_view)

    def show_render_view(self, call: Call[Empty]) -> Outcome[Answer]:
        """Opens the render view and its sidebar tab, applying the declared display settings."""
        category = self.at.members().get("bl_category")
        tabbed = EditorState.of(bpy.types.Region, {("active_panel_category",): category}, Some("UI")).map(lambda state: (state,)) if isinstance(category, str) else Ok(())
        settings = (("render_stage", self.stage), ("render_display_compositor", self.compositor), ("render_slot", self.slot))
        space_settings: dict[RnaPath, Value] = {("show_region_ui",): True, **{(name,): value for name, optional in settings for value in optional.to_list()}}

        def queued(at: Located, sidebar: EditorState, tab: tuple[EditorState, ...]) -> Outcome[None]:
            return call.identity.scheduler.queued(Arrangement(at=at, steps=(sidebar, *tab)))

        return joined(queued, revealed(call.context), EditorState.of(bpy.types.SpaceImageEditor, space_settings), tabbed).map(lambda _: Done())

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns the command revealing the view."""
        return (self.command,)


# --- [OVERLAYS]


def draw_masks(state: tuple[Texture[Color], ...], canvas: Canvas, /) -> None:
    """Draws each coverage over the unit frame with its associated tint."""
    match canvas.space:
        case bpy.types.SpaceImageEditor(zoom=zoom):
            filtered = min(float(zoom[0]), float(zoom[1])) < 1.0
            frame = Rect(x=0.0, y=0.0, width=1.0, height=1.0)
            for texture, (red, green, blue, alpha) in state:
                texture.filter_mode(filtered)
                canvas.picture(texture, frame, blend="ALPHA_PREMULT", color=(red * alpha, green * alpha, blue * alpha, alpha))
        case _:
            return


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [UPLOADS]


def coverage(plane: NDArray[numpy.float32]) -> Outcome[gpu.types.GPUTexture]:
    """Uploads top-first scalar coverage as an associated white `RGBA16F` texture."""
    return uploaded(numpy.broadcast_to(plane[..., None], (*plane.shape, 4)))


# --- [EDITORS]


def image_type(kinds: tuple[str, ...]) -> Setting:
    """Returns the condition that an image editor shows an image of one of `kinds`."""
    return Setting(descriptor=Descriptor(root=bpy.types.SpaceImageEditor, owner=("image",), prop=rna_definition(bpy.types.Image).properties["type"]), accepted=kinds)


def image_editor(shown: Condition | None = None, /) -> AreaQuery:
    """Queries the native Image Editor and Render Viewer subtypes under an optional display condition."""
    return AreaQuery(space=bpy.types.SpaceImageEditor, shows=Some(IMAGE_SURFACE if shown is None else IMAGE_SURFACE & shown))


def framed(region: bpy.types.Region) -> Rect:
    """Returns the displayed frame's rectangle in region pixels without NumPy wrapping."""
    view = region.view2d
    low, high = view.region_to_view(0.0, 0.0), view.region_to_view(float(region.width), float(region.height))
    left, bottom = low[0], low[1]
    dx, dy = high[0] - left, high[1] - bottom
    if min(dx, dy, region.width, region.height) > 0.0 and all(map(isfinite, (left, bottom, dx, dy))):
        width, height = region.width / dx, region.height / dy
        return Rect(x=-left * width, y=-bottom * height, width=width, height=height)
    return Rect(x=0.0, y=0.0, width=0.0, height=0.0)


def displayed_aspect(context: bpy.types.Context) -> Outcome[float]:
    """Returns the shown image's aspect from its editor's main-region frame."""
    return (
        editor_image(context)
        .to_result_with(partial(Fault.of, Reason.ABSENT, context.area, member="image"))
        .bind(lambda _: rooted(bpy.types.Area, context).bind(region_in))
        .map(framed)
        .filter_with(lambda frame: frame.height > 0.0, lambda frame: Fault.of(Reason.ABSENT, frame, member="displayed image frame"))
        .map(lambda frame: frame.width / frame.height)
    )


def viewing(context: bpy.types.Context) -> Outcome[Located]:
    """Returns the largest editor showing the calling scene's render, including pinned and detached viewers."""
    scene = context.scene

    def matches(at: Located) -> bool:
        match at.area.spaces.active:
            case bpy.types.SpaceImageEditor(is_render_viewer=True, render_scene=bpy.types.Scene() as selected):
                return selected == scene
            case _:
                return at.window.scene == scene

    return rooted(bpy.types.WindowManager, context).bind(
        lambda manager: option.of_optional(next(filter(matches, RENDERED.located(manager.windows)), None)).to_result_with(partial(Fault.of, Reason.ABSENT, scene, member="render viewer"))
    )


def revealed(context: bpy.types.Context) -> Outcome[Located]:
    """Returns the editor `viewing` finds, first opening the render view where the render display preference places it."""
    return viewing(context).or_else_with(
        lambda missed: (
            rooted(bpy.types.Window, context)
            .filter_with(lambda window: not window.screen.is_temporary, lambda _: missed)
            .bind(lambda _: called(bpy.ops.render.view_show, {}, context="INVOKE_DEFAULT"))
            .bind(lambda _: viewing(context))
        )
    )


def overlaid[S](
    read: Callable[[Metrics], Outcome[Option[S]]], drawn: Callable[[S, Canvas], object], shown: Condition, refreshes: tuple[Refresh, ...], *, draw_type: DrawType = "POST_PIXEL"
) -> Overlay[S]:
    """Places a drawing over the image editor while `shown` holds."""
    return Overlay(area=image_editor(shown), read=read, drawn=drawn, refreshes=refreshes, draw_type=draw_type)


# --- [COMPOSITION] ----------------------------------------------------------------------

IMAGE_SURFACE: Final = Setting(descriptor=Descriptor.of(bpy.types.Area, ("ui_type",), bpy.types.EnumProperty), accepted=("IMAGE_EDITOR", "RENDER_VIEWER"))
RENDER_VIEWER: Final[Setting] = Setting(descriptor=Descriptor(root=bpy.types.SpaceImageEditor, prop=rna_definition(bpy.types.SpaceImageEditor).properties["is_render_viewer"]), accepted=(True,))
RESULT: Final[Condition] = RENDER_VIEWER | image_type(("RENDER_RESULT",))
RENDERED: Final = image_editor(RESULT)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HANDLE", "RENDER_VIEWER", "RESULT", "RenderView", "coverage", "displayed_aspect", "draw_masks", "framed", "image_editor", "image_type", "overlaid", "revealed"]
