"""Normalized regions over an image editor, selected by pixel or edited by a native gizmo."""

from collections.abc import Callable
from functools import lru_cache, partial, wraps
from itertools import batched
import math
from typing import Annotated, Final, Literal, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import gpu
from gpu_extras.batch import batch_for_shader
from mathutils import Matrix, Vector
import msgspec
import numpy
from numpy.typing import NDArray
from rasm.editors.drawing.handlers import Refresh
from rasm.editors.drawing.programs import programs
from rasm.editors.drawing.rectangles import Rect
from rasm.editors.images.views import framed, HANDLE, overlaid, RESULT
from rasm.editors.resources.theme import display_color, Metrics

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Operator, Pick
from rasm.addons.commands.results import Answer
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.datablocks.evaluation.transforms import frame_delta
from rasm.datablocks.rna.conditions import Condition, Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import context_member, rna_definition
from rasm.editors.drawing.canvas import Canvas
from rasm.editors.drawing.state import draw_batch
from rasm.editors.elements.gizmos.groups import Gizmo, GizmoGroup
from rasm.editors.elements.gizmos.handles import point_handle
from rasm.editors.elements.gizmos.targets import TargetHandler
from rasm.rasters.geometry.frames import Quad, Rectangle
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

WINDOW: Final = Equals(descriptor=Descriptor(root=bpy.types.Context, owner=("region",), prop=rna_definition(bpy.types.Region).properties["type"]), accepted=("WINDOW",))

# --- [TYPES] ----------------------------------------------------------------------------


class Picked(bpy.types.PropertyGroup):
    """Pick point and sampled square half side."""

    x: Annotated[int, bpy.props.IntProperty(name="X", description="Pick column in region pixels", options={"HIDDEN", "SKIP_SAVE"})]
    y: Annotated[int, bpy.props.IntProperty(name="Y", description="Pick row in region pixels", options={"HIDDEN", "SKIP_SAVE"})]
    radius: Annotated[int, bpy.props.IntProperty(name="Sample Radius", description="Pixels sampled each side of pick", min=0, max=3)]


class QuadEdit(msgspec.Struct, frozen=True, kw_only=True):
    """Normalized quad with a writer bound to its owner and alignment frame."""

    quad: Quad
    write: Callable[[Quad], Outcome[None]]


class FrameRegion(msgspec.Struct, frozen=True, kw_only=True):
    """Quad in frame fractions edited through native image editor handles."""

    key: Identifier
    read: Callable[[bpy.types.Context], Outcome[Option[QuadEdit]]]
    transform: frozenset[Literal["TRANSLATE", "ROTATE", "SCALE", "SCALE_UNIFORM"]] = frozenset({"TRANSLATE", "SCALE"})
    corners: bool = False
    bounds: Option[Rectangle] = NOTHING
    shown: Condition = msgspec.field(default_factory=lambda: RESULT)
    refreshes: tuple[Refresh, ...] = ()

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns the handle group, cached quad outline, and edge batch cache cleanup when corners are edited."""
        cage = Gizmo(
            kind="GIZMO_GT_cage_2d",
            place=lambda state: Ok(Some(Matrix.Translation((*self.origin(state), 0.0)))),
            bind=TargetHandler[tuple[QuadEdit, Rect]].vector(read=self.caging, write=self.caged),
            properties={"transform": self.transform, "draw_options": frozenset()},
        )
        group = partial(GizmoGroup[tuple[QuadEdit, Rect]], key=self.key, space="IMAGE_EDITOR", read=self.held, condition=Some(self.shown))
        if not self.corners:
            return (group(gizmos=(cage,)),)
        corners = tuple(
            point_handle(TargetHandler[tuple[QuadEdit, Rect]].vector(read=partial(self.corner, index), write=partial(self.cornered, index)), size=HANDLE, origin=self.origin, style="CROSS_2D")
            for index in range(len(Quad().corners))
        )

        @lru_cache(maxsize=64)
        def outline(quad: Quad) -> gpu.types.GPUBatch:
            points = quad.corners
            return batch_for_shader(gpu.shader.from_builtin("POLYLINE_UNIFORM_COLOR"), "LINE_STRIP", {"pos": (*points, points[0])})

        def read(_metrics: Metrics) -> Outcome[Option[gpu.types.GPUBatch]]:
            return self.read(bpy.context).map(lambda found: found.map(lambda edit: outline(edit.quad)))

        def drawn(batch: gpu.types.GPUBatch, canvas: Canvas) -> None:
            draw_batch(batch, canvas.lines(1.0), color=display_color(canvas.metrics.theme.user_interface.gizmo_primary))

        return (group(gizmos=(*corners, cage)), programs(outline.cache_clear), overlaid(read, drawn, self.shown, self.refreshes, draw_type="POST_VIEW"))

    # --- [READS]

    def held(self, context: bpy.types.Context) -> Outcome[Option[tuple[QuadEdit, Rect]]]:
        """Reads the quad with the frame of the region drawing it."""
        frame = context_member(context, bpy.types.Region).to_option().map(framed).filter(lambda rect: rect.width > 0.0 and rect.height > 0.0)
        return self.read(context).map(lambda found: found.map2(lambda edit, rect: (edit, rect), frame))

    @staticmethod
    def origin(state: tuple[QuadEdit, Rect]) -> tuple[float, float]:
        """Frame origin in region pixels."""
        return state[1].x, state[1].y

    @staticmethod
    def caging(state: tuple[QuadEdit, Rect]) -> tuple[float, ...]:
        """Returns the cage frame in the native target's column order."""
        edit, frame = state
        return tuple(value for column in cage_frame(quad_pixels(edit.quad, frame)).transposed() for value in column)

    @staticmethod
    def corner(index: int, state: tuple[QuadEdit, Rect]) -> tuple[float, ...]:
        """Returns the corner offset from the frame origin in region pixels."""
        edit, frame = state
        x, y = edit.quad.corners[index]
        return Vector((x * frame.width, y * frame.height, 0.0)).to_tuple()

    # --- [WRITES]

    def caged(self, state: tuple[QuadEdit, Rect], values: tuple[float, ...]) -> Outcome[None]:
        """Writes the cage's transformed quad inside its bounds, refusing a singular source frame."""
        edit, frame = state
        pixels = quad_pixels(edit.quad, frame)
        original, target = cage_frame(pixels), Matrix(tuple(batched(values, 4, strict=True))).transposed()
        if target == original:
            return edit.write(edit.quad)
        shifted = all(target[row][:2] == original[row][:2] for row in range(2))
        return (
            frame_delta(original, target)
            .map(lambda delta: numpy.asarray(delta, dtype=numpy.float64))
            .bind(lambda change: edit.write(Quad.of(self.bounded((pixels @ change[:2, :2].T + change[:2, 3]) / (frame.width, frame.height), shifted=shifted))))
        )

    def cornered(self, index: int, state: tuple[QuadEdit, Rect], values: tuple[float, ...]) -> Outcome[None]:
        """Writes the quad with one corner at the handle's offset."""
        edit, frame = state
        if values == self.corner(index, state):
            return edit.write(edit.quad)
        corners = edit.quad.corners
        fractions = numpy.array((*corners[:index], (values[0] / frame.width, values[1] / frame.height), *corners[index + 1 :]))
        return edit.write(Quad.of(self.bounded(fractions, shifted=False)))

    def bounded(self, fractions: NDArray[numpy.float64], *, shifted: bool) -> NDArray[numpy.float64]:
        """Keeps corners inside the bounds, a shifted quad first moving whole as far as the bounds let it before any corner is clipped."""
        match self.bounds:
            case Some(box):
                floor, ceiling = numpy.array((box.left, box.bottom)), numpy.array((box.right, box.top))
                offset = numpy.clip(lower := fractions.min(axis=0), floor, numpy.maximum(ceiling - numpy.ptp(fractions, axis=0), floor)) - lower if shifted else 0.0
                return numpy.clip(fractions + offset, floor, ceiling)
            case _:
                return fractions


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PICKING]


def picking[P: Picked](cursor: "rna_enums.WindowCursorItems", form: type[P], taken: Callable[[Call[P], Rectangle], Outcome[Answer]], shown: Option[Condition] = NOTHING) -> Operator[P]:
    """Returns an operator reading a pick in the main region while `shown` holds as the normalized `Rectangle` `taken` edits."""

    @wraps(taken)
    def ran(call: Call[P]) -> Outcome[Answer]:
        return (
            (shown.default_value(RESULT) & WINDOW)
            .check(call.context)
            .bind(lambda _: combined(context_member(call.context, bpy.types.SpaceImageEditor), context_member(call.context, bpy.types.Region)).outcome)
            .bind(partial(regioned, call.properties))
            .bind(lambda box: taken(call, box))
        )

    return Operator(form=form, run=ran, invoke=Some(Pick(cursor=cursor)), seed=Some(lambda _properties, event, _identity: {"x": event.mouse_region_x, "y": event.mouse_region_y}))


def regioned(record: Picked, located: tuple[bpy.types.SpaceImageEditor, bpy.types.Region]) -> Outcome[Rectangle]:
    """Returns the picked pixel region in normalized coordinates for the native editor's active buffer."""
    space, region = located
    image = space.image
    coordinate = record.x, record.y
    at, zoom = region.view2d.region_to_view(*coordinate), space.zoom
    across, up = at[0], at[1]
    zoom_x, zoom_y = zoom[0], zoom[1]
    if image is None or not (0.0 <= across < 1.0 and 0.0 <= up < 1.0 and min(zoom_x, zoom_y) > 0.0):
        return Error(Fault.of(Reason.ABSENT, image, member=coordinate))
    frame = framed(region)
    width, height = round(frame.width / zoom_x), round(frame.height / zoom_y)
    if min(width, height) <= 0:
        return Error(Fault.of(Reason.ABSENT, image, member=coordinate))
    column, row = math.floor(across * width), math.floor(up * height)
    radius = record.radius
    return Ok(Rectangle(left=max(column - radius, 0) / width, bottom=max(row - radius, 0) / height, right=min(column + radius + 1, width) / width, top=min(row + radius + 1, height) / height))


# --- [CAGES]


def quad_pixels(quad: Quad, frame: Rect) -> NDArray[numpy.float64]:
    """Returns quad corners in pixels from the frame origin."""
    return numpy.asarray(quad.corners, dtype=numpy.float64) * numpy.asarray((frame.width, frame.height), dtype=numpy.float64)


def cage_frame(pixels: NDArray[numpy.float64]) -> Matrix:
    """Returns the frame the cage edits: the corner mean with the mean edge across and the mean edge up."""
    top_left, top_right, bottom_right, bottom_left = pixels
    (across_x, across_y), (up_x, up_y) = (top_right - top_left + bottom_right - bottom_left) / 2.0, (top_left - bottom_left + top_right - bottom_right) / 2.0
    center_x, center_y = pixels.mean(axis=0)
    return Matrix(((across_x, up_x, 0.0, center_x), (across_y, up_y, 0.0, center_y), (0.0, 0.0, 1.0, 0.0), (0.0, 0.0, 0.0, 1.0)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FrameRegion", "Picked", "QuadEdit", "picking"]
