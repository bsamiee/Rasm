"""Normalized regions over an image editor, selected by pixel or edited by a native gizmo."""

from collections.abc import Callable
from functools import lru_cache, partial, wraps
import math
from typing import Annotated, Final, Literal, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.extra.result import catch
import gpu
from gpu_extras.batch import batch_for_shader
from mathutils import Matrix
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.imaging.geometry.frames import Quad, Region
from rasm.records.faults import Fault, Outcome, paired, Reason

from ...commands.invocations import Pick
from ...commands.operators import Answer, Call, Operator
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions
from ...data.rna.conditions import Condition, Setting
from ...data.rna.descriptors import Descriptor
from ...data.rna.paths import rna_definition, root_in, rooted
from ...errors import HostReason
from ..drawing.canvas import Canvas, configured, draw_batch, programs, Rect
from ..drawing.handlers import DrawingPart, Refresh
from ..elements.gizmos import Gizmo, GizmoGroup, TargetHandler
from ..resources.theme import display_color, Metrics
from .views import framed, HANDLE, overlaid, RESULT

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [CONSTANTS] ------------------------------------------------------------------------

WINDOW: Final = Setting(descriptor=Descriptor(root=bpy.types.Context, owner=("region",), prop=rna_definition(bpy.types.Region).properties["type"]), accepted=("WINDOW",))

# --- [MODELS] ---------------------------------------------------------------------------


class Picked(bpy.types.PropertyGroup):
    """Pick point and sampled square half side."""

    x: Annotated[int, bpy.props.IntProperty(name="X", description="Pick column in region pixels", options={"HIDDEN", "SKIP_SAVE"})]
    y: Annotated[int, bpy.props.IntProperty(name="Y", description="Pick row in region pixels", options={"HIDDEN", "SKIP_SAVE"})]
    radius: Annotated[int, bpy.props.IntProperty(name="Sample Radius", description="Pixels sampled each side of pick", min=0, max=3)]


class FrameRegion(msgspec.Struct, frozen=True, kw_only=True):
    """Quad over images `shown` accepts in frame fractions, read and written through its owner and edited through one host cage."""

    # --- [STATE]

    key: Key
    read: Callable[[bpy.types.Context], Outcome[Option[Quad]]]
    write: Callable[[bpy.types.Context, Quad], Outcome[None]]
    transform: frozenset[Literal["TRANSLATE", "ROTATE", "SCALE", "SCALE_UNIFORM"]] = frozenset({"TRANSLATE", "SCALE"})
    corners: bool = False
    bounds: Option[Region] = NOTHING
    shown: Condition = msgspec.field(default_factory=lambda: RESULT)
    refreshes: tuple[Refresh, ...] = ()

    # --- [REGISTRATION]

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns the handle group, cached quad outline, and edge batch cache cleanup when corners are edited."""
        cage = Gizmo(
            kind="GIZMO_GT_cage_2d",
            place=self.origin,
            bind=TargetHandler[tuple[Quad, Rect]].vector(read=self.caging, write=self.caged),
            properties={"transform": self.transform, "draw_options": frozenset()},
        )
        corners = tuple(
            Gizmo(
                kind="GIZMO_GT_move_3d",
                place=self.origin,
                bind=TargetHandler[tuple[Quad, Rect]].vector(read=partial(self.corner, index), write=partial(self.cornered, index)),
                properties={"scale_basis": HANDLE, "draw_style": "CROSS_2D"},
            )
            for index in range(len(Quad().corners) if self.corners else 0)
        )
        group = GizmoGroup(key=self.key, space="IMAGE_EDITOR", gizmos=(*corners, cage), read=self.held, condition=Some(self.shown))
        match self.corners:
            case False:
                return (group,)
            case True:

                @lru_cache(maxsize=64)
                def batched(quad: Quad) -> gpu.types.GPUBatch:
                    corners = quad.corners
                    return batch_for_shader(gpu.shader.from_builtin("POLYLINE_UNIFORM_COLOR"), "LINE_STRIP", {"pos": (*corners, corners[0])})

                def read(_metrics: Metrics) -> Outcome[Option[gpu.types.GPUBatch]]:
                    return self.read(bpy.context).map(lambda found: found.map(batched))

                def drawn(batch: gpu.types.GPUBatch, canvas: Canvas) -> None:
                    program = canvas.lines(1.0)
                    color = display_color(canvas.metrics.ui.gizmo_primary)
                    draw_batch(batch, configured(program, partial(program[0].uniform_float, "color", color)))

                edges = DrawingPart(read=read, drawn=drawn, draw_type="POST_VIEW")
                return (group, programs(batched.cache_clear), overlaid(edges, self.shown, self.refreshes))

    # --- [READS]

    def held(self, context: bpy.types.Context) -> Outcome[Option[tuple[Quad, Rect]]]:
        """Reads the quad with the frame of the region drawing it."""
        frame = root_in(bpy.types.Region, context).map(framed).filter(lambda rect: rect.width > 0.0 and rect.height > 0.0)
        return self.read(context).map(lambda found: found.map2(lambda quad, rect: (quad, rect), frame))

    @staticmethod
    def origin(state: tuple[Quad, Rect]) -> Outcome[Option[Matrix]]:
        """Places a handle at the frame origin."""
        return Ok(Some(Matrix.Translation((state[1].x, state[1].y, 0.0))))

    @staticmethod
    def caging(state: tuple[Quad, Rect]) -> tuple[float, ...]:
        """Returns the cage frame in the native target's column order."""
        return tuple(map(float, numpy.asarray(cage_frame(quad_pixels(*state))).ravel(order="F")))

    @staticmethod
    def corner(index: int, state: tuple[Quad, Rect]) -> tuple[float, ...]:
        """Returns the corner offset from the frame origin in region pixels."""
        quad, frame = state
        x, y = quad.corners[index]
        return x * frame.width, y * frame.height, 0.0

    # --- [WRITES]

    def caged(self, context: bpy.types.Context, values: tuple[float, ...]) -> Outcome[None]:
        """Writes the cage's transformed quad inside its bounds, refusing a singular source frame."""

        def rewritten(quad: Quad, frame: Rect) -> Outcome[None]:
            pixels = quad_pixels(quad, frame)
            original, target = cage_frame(pixels), Matrix(numpy.reshape(values, (4, 4)).tolist()).transposed()
            shifted = numpy.array_equal(numpy.asarray(target.to_2x2()), numpy.asarray(original.to_2x2()))
            return (
                catch(original.inverted, exception=ValueError)()
                .map_error(partial(Fault.of, HostReason.REFUSED, "mathutils.Matrix.inverted"))
                .map(lambda inverse: numpy.asarray(target @ inverse))
                .bind(lambda change: self.write(context, Quad.of(self.bounded((pixels @ change[:2, :2].T + change[:2, 3]) / (frame.width, frame.height), shifted=shifted))))
            )

        return self.pressed(context).bind(lambda pair: rewritten(*pair))

    def cornered(self, index: int, context: bpy.types.Context, values: tuple[float, ...]) -> Outcome[None]:
        """Writes the quad with one corner at the handle's offset."""

        def rewritten(quad: Quad, frame: Rect) -> Outcome[None]:
            fractions = numpy.array(quad.corners)
            fractions[index] = values[0] / frame.width, values[1] / frame.height
            return self.write(context, Quad.of(self.bounded(fractions, shifted=False)))

        return self.pressed(context).bind(lambda pair: rewritten(*pair))

    def pressed(self, context: bpy.types.Context) -> Outcome[tuple[Quad, Rect]]:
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


def picking[P: Picked](cursor: "rna_enums.WindowCursorItems", form: type[P], taken: Callable[[Call[P], Region], Outcome[Answer]], shown: Option[Condition] = NOTHING) -> Operator[P]:
    """Returns an operator reading a pick in the main region while `shown` holds as the normalized `Region` `taken` edits."""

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


def regioned(record: Picked, located: tuple[bpy.types.SpaceImageEditor, bpy.types.Region]) -> Outcome[Region]:
    """Returns the picked pixel region in normalized coordinates for the native editor's active buffer."""
    space, region = located
    frame = framed(region)
    zoom = space.zoom
    zoom_x, zoom_y = float(zoom[0]), float(zoom[1])
    match space.image, frame.contains(record.x, record.y), zoom_x > 0.0 and zoom_y > 0.0:
        case bpy.types.Image(), True, True:
            width, height = round(frame.width / zoom_x), round(frame.height / zoom_y)
            column = math.floor((record.x - frame.x) / zoom_x)
            row = math.floor((record.y - frame.y) / zoom_y)
            match 0 <= column < width and 0 <= row < height:
                case True:
                    radius = record.radius
                    return Ok(
                        Region(left=max(column - radius, 0) / width, bottom=max(row - radius, 0) / height, right=min(column + radius + 1, width) / width, top=min(row + radius + 1, height) / height)
                    )
                case False:
                    pass
        case _:
            pass
    return Error(Fault.of(Reason.ABSENT, space.image, member=(record.x, record.y)))


# --- [CAGES]


def quad_pixels(quad: Quad, frame: Rect) -> NDArray[numpy.float64]:
    """Returns quad corners in pixels from the frame origin."""
    return numpy.asarray(quad.corners) * (frame.width, frame.height)


def cage_frame(pixels: NDArray[numpy.float64]) -> Matrix:
    """Returns the frame the cage edits: the corner mean with the mean edge across and the mean edge up."""
    top_left, top_right, bottom_right, bottom_left = pixels
    (across_x, across_y), (up_x, up_y) = (top_right - top_left + bottom_right - bottom_left) / 2.0, (top_left - bottom_left + top_right - bottom_right) / 2.0
    center_x, center_y = pixels.mean(axis=0)
    return Matrix(((across_x, up_x, 0.0, center_x), (across_y, up_y, 0.0, center_y), (0.0, 0.0, 1.0, 0.0), (0.0, 0.0, 0.0, 1.0)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FrameRegion", "Picked", "picking"]
