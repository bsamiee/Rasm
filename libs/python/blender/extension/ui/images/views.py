"""Image editor views, Blender 5.4 Render Viewer queries, cached quad outlines, and normalized frame cages."""

from collections import OrderedDict
from collections.abc import Callable
from functools import partial, wraps
import math
from typing import Annotated, ClassVar, Final, Literal, Self, TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import gpu
from gpu_extras.batch import batch_for_shader
from mathutils import Matrix
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records import Fault, joined, Outcome, paired, Reason

from ...commands.invocations import Pick
from ...commands.operators import Answer, Call, called, Done, Empty, Operator
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions
from ...data.rna.conditions import Condition, Setting
from ...data.rna.descriptors import Descriptor
from ...data.rna.paths import rna_definition, root_in, rooted
from ...errors import HostReason
from ..drawing.canvas import Canvas, ColorTransfer, configured, draw_batch, DrawType, programs, Rect
from ..drawing.handlers import Drawing, Overlay, Part, Refresh
from ..elements.gizmos import Gizmo, GizmoGroup, TargetHandler
from ..elements.panels import Beside, Sidebar
from ..resources.previews import Texture, uploaded
from ..resources.theme import Color, display_color, Metrics, Shade
from ..screens.areas import AreaQuery, Arrangement, EditorState, Located, region_in, render_viewer_image

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type EdgeCacheKey = tuple[tuple[tuple[float, float], ...], int, int]

# --- [CONSTANTS] ------------------------------------------------------------------------

HANDLE: Final = 0.2
MAX_EDGE_BATCHES: Final = 64
WINDOW: Final = Setting(descriptor=Descriptor(root=bpy.types.Context, owner=("region",), prop=rna_definition(bpy.types.Region).properties["type"]), accepted=("WINDOW",))

# --- [STATE] ----------------------------------------------------------------------------

EDGE_BATCHES: Final[OrderedDict[EdgeCacheKey, gpu.types.GPUBatch]] = OrderedDict()

# --- [MODELS] ---------------------------------------------------------------------------

# --- [GEOMETRY]


class FrameBox(msgspec.Struct, frozen=True, kw_only=True):
    """Axis-aligned normalized frame bounds from the bottom-left corner without external imaging dependencies."""

    left: float = 0.0
    bottom: float = 0.0
    right: float = 1.0
    top: float = 1.0

    def __post_init__(self) -> None:
        """Refuses non-finite or inverted frame bounds."""
        if not all(math.isfinite(value) for value in (self.left, self.bottom, self.right, self.top)) or self.left > self.right or self.bottom > self.top:
            raise ValueError(self)

    @classmethod
    def bounding(cls, points: NDArray[numpy.float64]) -> Self:
        """Returns frame bounds spanning the first two components of `points`."""
        corners = points[..., :2].reshape(-1, 2)
        (left, bottom), (right, top) = corners.min(axis=0), corners.max(axis=0)
        return cls(left=float(left), bottom=float(bottom), right=float(right), top=float(top))


class FrameQuad(msgspec.Struct, frozen=True, kw_only=True):
    """Normalized image quad corners clockwise from top-left without external imaging dependencies."""

    corners: tuple[tuple[float, float], tuple[float, float], tuple[float, float], tuple[float, float]] = ((0.0, 1.0), (1.0, 1.0), (1.0, 0.0), (0.0, 0.0))

    @classmethod
    def of(cls, samples: NDArray[numpy.float64]) -> Self:
        """Reads corners from the first two components of the first four samples."""
        first, second, third, fourth = ((float(row[0]), float(row[1])) for row in samples[:4])
        return cls(corners=(first, second, third, fourth))

    @classmethod
    def of_box(cls, box: FrameBox) -> Self:
        """Returns corners of an axis-aligned normalized frame box."""
        return cls(corners=((box.left, box.top), (box.right, box.top), (box.right, box.bottom), (box.left, box.bottom)))


# --- [VIEWS]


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


class Picked(bpy.types.PropertyGroup):
    """Pick point and sampled square half side."""

    x: Annotated[int, bpy.props.IntProperty(name="X", description="Pick column in region pixels", options={"HIDDEN", "SKIP_SAVE"})]
    y: Annotated[int, bpy.props.IntProperty(name="Y", description="Pick row in region pixels", options={"HIDDEN", "SKIP_SAVE"})]
    radius: Annotated[int, bpy.props.IntProperty(name="Sample Radius", description="Pixels sampled each side of pick", min=0, max=3)]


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


class Edges(msgspec.Struct, frozen=True, kw_only=True):
    """Part outlining a frame quad in a theme color with geometry + viewport cached `GPUBatch`."""

    draw_type: ClassVar[DrawType] = "POST_VIEW"
    quad: Callable[[bpy.types.Context], Outcome[Option[FrameQuad]]]
    role: Callable[[bpy.types.ThemeUserInterface], Shade]

    def read(self, _metrics: Metrics, /) -> Outcome[Option[gpu.types.GPUBatch]]:
        """Looks up or builds the closed corner strip batch keyed by quad geometry and viewport dimensions."""
        _, _, viewport_w, viewport_h = gpu.state.viewport_get()

        def batched(held: FrameQuad) -> gpu.types.GPUBatch:
            key: EdgeCacheKey = (held.corners, viewport_w, viewport_h)
            cached = EDGE_BATCHES.get(key)
            if cached is not None:
                EDGE_BATCHES.move_to_end(key)
                return cached
            batch = batch_for_shader(gpu.shader.from_builtin("POLYLINE_UNIFORM_COLOR"), "LINE_STRIP", {"pos": (*held.corners, held.corners[0])})
            EDGE_BATCHES[key] = batch
            EDGE_BATCHES.move_to_end(key)
            if len(EDGE_BATCHES) > MAX_EDGE_BATCHES:
                EDGE_BATCHES.popitem(last=False)
            return batch

        return self.quad(bpy.context).map(lambda found: found.map(batched))

    def drawn(self, state: gpu.types.GPUBatch, canvas: Canvas, /) -> None:
        """Draws the cached strip in the role's theme color."""
        lines = canvas.lines(1.0)
        draw_batch(state, configured(lines, partial(lines[0].uniform_float, "color", display_color(self.role(canvas.metrics.preferences.themes[0].user_interface)))))


# --- [CAGES]


class FrameRegion(msgspec.Struct, frozen=True, kw_only=True):
    """Quad over images `shown` accepts in frame fractions, read and written through its owner and edited through one host cage."""

    # --- [STATE]

    key: Key
    read: Callable[[bpy.types.Context], Outcome[Option[FrameQuad]]]
    write: Callable[[bpy.types.Context, FrameQuad], Outcome[None]]
    transform: frozenset[Literal["TRANSLATE", "ROTATE", "SCALE", "SCALE_UNIFORM"]] = frozenset({"TRANSLATE", "SCALE"})
    corners: bool = False
    bounds: Option[FrameBox] = NOTHING
    shown: Condition = msgspec.field(default_factory=lambda: RESULT)
    refreshes: tuple[Refresh, ...] = ()

    # --- [REGISTRATION]

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns the handle group, cached quad outline, and edge batch cache cleanup when corners are edited."""
        cage = Gizmo(
            kind="GIZMO_GT_cage_2d",
            place=self.origin,
            bind=TargetHandler[tuple[float, ...], tuple[FrameQuad, Rect]](get=self.caging, set=self.caged),
            properties={"transform": self.transform, "draw_options": frozenset()},
        )
        corners = tuple(
            Gizmo(
                kind="GIZMO_GT_move_3d",
                place=self.origin,
                bind=TargetHandler[tuple[float, ...], tuple[FrameQuad, Rect]](get=partial(self.corner, index), set=partial(self.cornered, index)),
                properties={"scale_basis": HANDLE, "draw_style": "CROSS_2D"},
            )
            for index in range(len(FrameQuad().corners) if self.corners else 0)
        )
        group = GizmoGroup(key=self.key, space="IMAGE_EDITOR", gizmos=(*corners, cage), read=self.held, condition=Some(self.shown))
        return (group, *((overlaid(Edges(quad=self.read, role=lambda ui: ui.gizmo_primary), self.shown, self.refreshes), VIEW_PROGRAMS) if self.corners else ()))

    # --- [READS]

    def held(self, context: bpy.types.Context) -> Outcome[Option[tuple[FrameQuad, Rect]]]:
        """Reads the quad with the frame of the region drawing it."""
        return self.read(context).map(lambda found: found.bind(lambda quad: root_in(bpy.types.Region, context).map(lambda region: (quad, framed(region)))))

    @staticmethod
    def origin(state: tuple[FrameQuad, Rect]) -> Outcome[Option[Matrix]]:
        """Places a handle at the frame origin."""
        return Ok(Some(Matrix.Translation((state[1].x, state[1].y, 0.0))))

    @staticmethod
    def caging(state: tuple[FrameQuad, Rect]) -> tuple[float, ...]:
        """Returns the cage frame in the native target's column order."""
        return tuple(map(float, numpy.asarray(cage_frame(quad_pixels(*state))).ravel(order="F")))

    @staticmethod
    def corner(index: int, state: tuple[FrameQuad, Rect]) -> tuple[float, ...]:
        """Returns the corner offset from the frame origin in region pixels."""
        quad, frame = state
        x, y = quad.corners[index]
        return x * frame.width, y * frame.height, 0.0

    # --- [WRITES]

    def caged(self, context: bpy.types.Context, values: tuple[float, ...]) -> Outcome[None]:
        """Writes the cage's transformed quad inside its bounds, refusing a singular source frame."""

        def rewritten(quad: FrameQuad, frame: Rect) -> Outcome[None]:
            pixels = quad_pixels(quad, frame)
            original, target = cage_frame(pixels), Matrix(numpy.reshape(values, (4, 4)).tolist()).transposed()
            shifted = numpy.array_equal(numpy.asarray(target.to_2x2()), numpy.asarray(original.to_2x2()))
            return (
                catch(original.inverted, exception=ValueError)()
                .map_error(partial(Fault.of, HostReason.REFUSED, "mathutils.Matrix.inverted"))
                .map(lambda inverse: numpy.asarray(target @ inverse))
                .bind(lambda change: self.write(context, FrameQuad.of(self.bounded((pixels @ change[:2, :2].T + change[:2, 3]) / (frame.width, frame.height), shifted=shifted))))
            )

        return self.pressed(context).bind(lambda pair: rewritten(*pair))

    def cornered(self, index: int, context: bpy.types.Context, values: tuple[float, ...]) -> Outcome[None]:
        """Writes the quad with one corner at the handle's offset."""

        def rewritten(quad: FrameQuad, frame: Rect) -> Outcome[None]:
            fractions = numpy.array(quad.corners)
            fractions[index] = values[0] / frame.width, values[1] / frame.height
            return self.write(context, FrameQuad.of(self.bounded(fractions, shifted=False)))

        return self.pressed(context).bind(lambda pair: rewritten(*pair))

    def pressed(self, context: bpy.types.Context) -> Outcome[tuple[FrameQuad, Rect]]:
        """Reads the quad and frame under a handle, absent fault while the owner holds none."""
        return self.held(context).bind(lambda found: found.to_result_with(partial(Fault.of, Reason.ABSENT, context.area, member=self.key)))

    def bounded(self, fractions: NDArray[numpy.float64], *, shifted: bool) -> NDArray[numpy.float64]:
        """Keeps corners inside the bounds, a shifted quad first moving whole as far as the bounds let it before any corner is clipped."""
        match self.bounds:
            case Some(box):
                floor, ceiling = numpy.array((box.left, box.bottom)), numpy.array((box.right, box.top))
                lower = fractions.min(axis=0)
                offset = numpy.clip(lower, floor, numpy.maximum(ceiling - numpy.ptp(fractions, axis=0), floor)) - lower if shifted else 0.0
                return numpy.clip(fractions + offset, floor, ceiling)
            case _:
                return fractions


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [UPLOADS]


def coverage(plane: NDArray[numpy.float32]) -> Outcome[gpu.types.GPUTexture]:
    """Uploads top-first scalar coverage as an associated white `RGBA16F` texture."""
    return uploaded(numpy.broadcast_to(plane[..., None], (*plane.shape, 4)))


# --- [EDITORS]


def image_type(kinds: tuple[str, ...]) -> Setting:
    """Returns the condition that an image editor shows an image of one of `kinds`."""
    return Setting(descriptor=Descriptor(root=bpy.types.SpaceImageEditor, owner=("image",), prop=rna_definition(bpy.types.Image).properties["type"]), accepted=kinds)


def active_render_image(scene: bpy.types.Scene, space: bpy.types.SpaceImageEditor, /) -> Option[bpy.types.Image]:
    """Resolves the image displayed in a Blender 5.4 Render Viewer via `Scene.render_image` / `Scene.viewer_image`."""
    return render_viewer_image(scene, space)


def image_editor(shown: Condition) -> AreaQuery:
    """Returns the query over image editors whose space `shown` accepts."""
    return AreaQuery(space=bpy.types.SpaceImageEditor, ui_type=Some("IMAGE_EDITOR"), shows=Some(shown))


def framed(region: bpy.types.Region) -> Rect:
    """Returns the displayed frame's rectangle in region pixels without NumPy wrapping."""
    view = region.view2d
    raw_left, raw_bottom = view.region_to_view(0.0, 0.0)
    raw_right, raw_top = view.region_to_view(float(region.width), float(region.height))
    left, bottom, right, top = float(raw_left), float(raw_bottom), float(raw_right), float(raw_top)
    if not all(map(math.isfinite, (left, bottom, right, top))) or right <= left or top <= bottom or region.width <= 0 or region.height <= 0:
        return Rect(x=0.0, y=0.0, width=0.0, height=0.0)
    width, height = region.width / (right - left), region.height / (top - bottom)
    return Rect(x=-left * width, y=-bottom * height, width=width, height=height)


def displayed_aspect(context: bpy.types.Context) -> Outcome[float]:
    """Returns the shown image's aspect from its editor's main-region frame."""
    return (
        rooted(bpy.types.SpaceImageEditor, context)
        .bind(
            lambda space: (
                root_in(bpy.types.Scene, context)
                .bind(lambda scene: active_render_image(scene, space))
                .or_else_with(lambda: option.of_optional(space.image))
                .to_result_with(partial(Fault.of, Reason.ABSENT, space, member="image"))
            )
        )
        .bind(lambda _: rooted(bpy.types.Area, context).bind(region_in))
        .map(framed)
        .map(lambda frame: frame.width / frame.height)
    )


def viewing(context: bpy.types.Context) -> Outcome[Located]:
    """Returns the largest editor acting as a 5.4 Render Viewer or showing Render Result in a window of the context scene."""
    return rooted(bpy.types.WindowManager, context).bind(lambda manager: RENDERED.first(window for window in manager.windows if window.scene == context.scene))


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


# --- [PICKS]


def picking[P: Picked](cursor: "rna_enums.WindowCursorItems", form: type[P], taken: Callable[[Call[P], FrameBox], Outcome[Answer]], shown: Option[Condition] = NOTHING) -> Operator[P]:
    """Returns an operator reading a pick in the main region while `shown` holds as the normalized `FrameBox` `taken` edits."""

    @wraps(taken)
    def ran(call: Call[P]) -> Outcome[Answer]:
        return (
            (shown.default_value(RESULT) & WINDOW)
            .check(call.context)
            .bind(lambda _: paired(rooted(bpy.types.SpaceImageEditor, call.context), rooted(bpy.types.Region, call.context)))
            .bind(partial(regioned, call.properties))
            .bind(lambda box: taken(call, box))
        )

    return Operator(form=form, run=ran, invoke=Some(Pick(cursor=cursor)), seed=Some(lambda _properties, event, _identity: {"x": event.mouse_region_x, "y": event.mouse_region_y}))


def regioned(record: Picked, located: tuple[bpy.types.SpaceImageEditor, bpy.types.Region]) -> Outcome[FrameBox]:
    """Returns the normalized `FrameBox` around the picked image pixel without NumPy wrapping of 2-element UV tuples."""
    space, region = located
    zoom_x, zoom_y = float(space.zoom[0]), float(space.zoom[1])
    frame = framed(region)
    width, height = round(frame.width / zoom_x), round(frame.height / zoom_y)
    raw_x, raw_y = region.view2d.region_to_view(record.x, record.y)
    column, row = math.floor(float(raw_x) * width), math.floor(float(raw_y) * height)
    if not (0 <= column < width and 0 <= row < height):
        return option.of_optional(None).to_result_with(partial(Fault.of, Reason.ABSENT, space.image, member=f"pixel {column}, {row}"))
    left = min(max((column - record.radius) / width, 0.0), 1.0)
    bottom = min(max((row - record.radius) / height, 0.0), 1.0)
    right = min(max((column + record.radius + 1) / width, 0.0), 1.0)
    top = min(max((row + record.radius + 1) / height, 0.0), 1.0)
    return Ok(FrameBox(left=left, bottom=bottom, right=right, top=top))


# --- [CAGES]


def quad_pixels(quad: FrameQuad, frame: Rect) -> NDArray[numpy.float64]:
    """Returns quad corners in pixels from the frame origin."""
    return numpy.asarray(quad.corners) * (frame.width, frame.height)


def cage_frame(pixels: NDArray[numpy.float64]) -> Matrix:
    """Returns the frame the cage edits: the corner mean with the mean edge across and the mean edge up."""
    top_left, top_right, bottom_right, bottom_left = pixels
    (across_x, across_y), (up_x, up_y) = (top_right - top_left + bottom_right - bottom_left) / 2.0, (top_left - bottom_left + top_right - bottom_right) / 2.0
    center_x, center_y = pixels.mean(axis=0)
    return Matrix(((across_x, up_x, 0.0, center_x), (across_y, up_y, 0.0, center_y), (0.0, 0.0, 1.0, 0.0), (0.0, 0.0, 0.0, 1.0)))


# --- [COMPOSITION] ----------------------------------------------------------------------

RENDER_VIEWER: Final[Setting] = Setting(descriptor=Descriptor(root=bpy.types.SpaceImageEditor, prop=rna_definition(bpy.types.SpaceImageEditor).properties["is_render_viewer"]), accepted=(True,))
RESULT: Final[Condition] = RENDER_VIEWER | image_type(("RENDER_RESULT",))
RENDERED: Final = image_editor(RESULT)
VIEW_PROGRAMS: Final = programs(EDGE_BATCHES.clear)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "HANDLE",
    "RENDER_VIEWER",
    "RESULT",
    "VIEW_PROGRAMS",
    "FrameBox",
    "FrameQuad",
    "FrameRegion",
    "Masks",
    "Picked",
    "RenderView",
    "active_render_image",
    "coverage",
    "displayed_aspect",
    "framed",
    "image_type",
    "overlaid",
    "picking",
    "revealed",
]
