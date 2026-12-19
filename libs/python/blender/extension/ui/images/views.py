"""Image editor framing, render views, and overlays."""

from collections.abc import Callable
from functools import partial
import math
from typing import ClassVar, Final, Literal, TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq
import gpu
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import Fault, joined, Outcome, Reason

from ...commands.native import called
from ...commands.operators import Answer, Call, Done, Empty, Operator
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions
from ...data.rna.conditions import Condition, Setting
from ...data.rna.descriptors import Descriptor
from ...data.rna.paths import rna_definition, rooted
from ..drawing.canvas import Canvas, ColorTransfer, DrawType, Rect
from ..drawing.handlers import Drawing, Overlay, Part, Refresh
from ..elements.panels import Beside, Sidebar
from ..resources.previews import Texture, uploaded
from ..resources.theme import Color, Metrics
from ..screens.areas import AreaQuery, Arrangement, editor_image, EditorState, Located, region_in

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


# --- [CONSTANTS] ------------------------------------------------------------------------

HANDLE: Final = 0.2

# --- [MODELS] ---------------------------------------------------------------------------


class RenderView(msgspec.Struct, frozen=True, kw_only=True):
    """Blender 5.4 Render Viewer revealed with its Sidebar turned to `at` and optional 5.4 render stage, compositor mode, and slot."""

    at: Beside | Sidebar
    stage: "Option[rna_enums.SpaceImageRenderStageItems]" = NOTHING
    compositor: Option[Literal["OUTPUT", "ACTIVE_VIEWER"]] = NOTHING
    slot: Option[str] = NOTHING

    @property
    def command(self) -> Operator[Empty]:
        """Command revealing the view at the placement's tab."""
        return Operator(options=frozenset(), form=Empty, run=self.show_render_view)

    def show_render_view(self, call: Call[Empty]) -> Outcome[Answer]:
        """Shows the 5.4 Render Viewer with its Sidebar open at the placement's tab and optional stage/compositor/slot settings."""
        category = option.of_optional(self.at.members().get("bl_category")).bind(lambda tab: option.of_optional(try_downcast(str, tab)))
        tabbed = category.map(lambda tab: EditorState.of(bpy.types.Region, {("active_panel_category",): tab}, Some("UI")).map(lambda state: (state,))).default_value(Ok(()))
        space_settings = {
            ("show_region_ui",): True,
            **self.stage.map(lambda value: {("render_stage",): value}).default_value({}),
            **self.compositor.map(lambda value: {("render_display_compositor",): value}).default_value({}),
            **self.slot.map(lambda value: {("render_slot",): value}).default_value({}),
        }

        def queued(at: Located, sidebar: EditorState, tab: tuple[EditorState, ...]) -> Outcome[None]:
            return call.identity.scheduler.queued(Arrangement(at=at, steps=(sidebar, *tab)))

        return joined(queued, revealed(call.context), EditorState.of(bpy.types.SpaceImageEditor, space_settings), tabbed).map(lambda _: Done())

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns the command revealing the view."""
        return (self.command,)


# --- [OVERLAYS]


class Masks(msgspec.Struct, frozen=True, kw_only=True):
    """Part reading uploaded tints and drawing them over the frame."""

    draw_type: ClassVar[DrawType] = "POST_VIEW"
    read: Callable[[Metrics], Outcome[Option[tuple[Texture[Color], ...]]]]

    @staticmethod
    def drawn(state: tuple[Texture[Color], ...], canvas: Canvas, /) -> None:
        """Draws each coverage over the unit frame in its tint associated with its alpha, nearest filtering past full zoom."""
        match canvas.space:
            case bpy.types.SpaceImageEditor(zoom=zoom):
                filtered = min(float(zoom[0]), float(zoom[1])) < 1.0
                frame = Rect(x=0.0, y=0.0, width=1.0, height=1.0)

                def pictured(entry: Texture[Color]) -> None:
                    texture, (red, green, blue, alpha) = entry
                    texture.filter_mode(filtered)
                    canvas.picture(texture, frame, blend="ALPHA_PREMULT", color=(red * alpha, green * alpha, blue * alpha, alpha), transfer=ColorTransfer.RAW)

                seq.iter(pictured)(state)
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
    left, bottom, right, top = float(low[0]), float(low[1]), float(high[0]), float(high[1])
    match all(map(math.isfinite, (left, bottom, right, top))) and right > left and top > bottom and region.width > 0 and region.height > 0:
        case True:
            width, height = region.width / (right - left), region.height / (top - bottom)
            return Rect(x=-left * width, y=-bottom * height, width=width, height=height)
        case False:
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


def overlaid[S](part: Part[S], shown: Condition, refreshes: tuple[Refresh, ...]) -> Overlay[S]:
    """Places a part over the image editor while `shown` holds, in the draw phase the part states."""
    return Overlay(drawing=Drawing(area=image_editor(shown), part=part, refreshes=refreshes))


# --- [COMPOSITION] ----------------------------------------------------------------------

IMAGE_SURFACE: Final = Setting(descriptor=Descriptor.of(bpy.types.Area, ("ui_type",), bpy.types.EnumProperty), accepted=("IMAGE_EDITOR", "RENDER_VIEWER"))
RENDER_VIEWER: Final[Setting] = Setting(descriptor=Descriptor(root=bpy.types.SpaceImageEditor, prop=rna_definition(bpy.types.SpaceImageEditor).properties["is_render_viewer"]), accepted=(True,))
RESULT: Final[Condition] = RENDER_VIEWER | image_type(("RENDER_RESULT",))
RENDERED: Final = image_editor(RESULT)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HANDLE", "RENDER_VIEWER", "RESULT", "Masks", "RenderView", "coverage", "displayed_aspect", "framed", "image_editor", "image_type", "overlaid", "revealed"]
