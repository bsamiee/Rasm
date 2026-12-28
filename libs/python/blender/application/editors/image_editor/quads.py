"""Pick a rectangle of the shown image, or drag the four corners of one, in shares of its frame."""

from collections.abc import Callable, Iterable
from functools import lru_cache, partial, wraps
from itertools import batched
import math
from typing import Annotated, Final, Literal, TYPE_CHECKING

import bpy
from expression import Error, Ok, Option, Some
from mathutils import Matrix, Vector
import msgspec
import numpy
from numpy.typing import NDArray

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
from rasm.editors.drawing.geometry import Geometry
from rasm.editors.drawing.overlays import Overlay, RedrawTrigger
from rasm.editors.elements.gizmos.groups import Gizmo, GizmoGroup
from rasm.editors.elements.gizmos.handles import point_handle
from rasm.editors.elements.gizmos.targets import TargetHandler
from rasm.editors.image_editor.viewers import image_editors, image_rect, RENDER_SHOWN
from rasm.editors.rectangles import Rect
from rasm.editors.theme import display_color, Metrics
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

HANDLE_SCALE: Final = 0.2
_IN_WINDOW: Final = Equals(descriptor=Descriptor(root=bpy.types.Context, owner=("region",), prop=rna_definition(bpy.types.Region).properties["type"]), accepted=("WINDOW",))

# --- [TYPES] ----------------------------------------------------------------------------

type Corners = tuple[tuple[float, float], tuple[float, float], tuple[float, float], tuple[float, float]]


class PickPoint(bpy.types.PropertyGroup):
    """Picked region pixel and how far around it to reach."""

    x: Annotated[int, bpy.props.IntProperty(name="X", description="Pick column in region pixels", options={"HIDDEN", "SKIP_SAVE"})]
    y: Annotated[int, bpy.props.IntProperty(name="Y", description="Pick row in region pixels", options={"HIDDEN", "SKIP_SAVE"})]
    radius: Annotated[int, bpy.props.IntProperty(name="Sample Radius", description="Pixels sampled each side of pick", min=0, max=3)]


class QuadEdit(msgspec.Struct, frozen=True, kw_only=True):
    """Four corners in frame shares, clockwise from the top left, and what a drag writes."""

    corners: Corners
    write: Callable[[Corners], Outcome[None]]


class QuadHandles(msgspec.Struct, frozen=True, kw_only=True):
    """Handles moving a quad over the shown image: a cage for `transform`, and with `corners` one per corner and the outline.

    `bounds` keeps the quad inside a rectangle of the frame. A quad moved whole stops at its edge before any corner is clipped.
    """

    key: Identifier
    read: Callable[[bpy.types.Context], Outcome[Option[QuadEdit]]]
    transform: frozenset[Literal["TRANSLATE", "ROTATE", "SCALE", "SCALE_UNIFORM"]] = frozenset({"TRANSLATE", "SCALE"})
    corners: bool = False
    bounds: Rect | None = None
    shown: Condition = msgspec.field(default_factory=lambda: RENDER_SHOWN)
    triggers: tuple[RedrawTrigger, ...] = ()

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns the handles, and the outline when corners show."""
        handler = TargetHandler[tuple[QuadEdit, Rect]]
        cage = Gizmo(
            kind="GIZMO_GT_cage_2d",
            place=lambda state: Ok(Some(Matrix.Translation((*_origin(state), 0.0)))),
            bind=handler.vector(read=_cage, write=self._transformed),
            properties={"transform": self.transform, "draw_options": frozenset()},
        )
        group = partial(GizmoGroup[tuple[QuadEdit, Rect]], key=self.key, space="IMAGE_EDITOR", read=self._held, condition=Some(self.shown))
        if not self.corners:
            return (group(gizmos=(cage,)),)
        points = tuple(point_handle(handler.vector(read=partial(_corner, index), write=partial(self._moved, index)), size=HANDLE_SCALE, origin=_origin, style="CROSS_2D") for index in range(4))

        @lru_cache(maxsize=64)
        def outline(corners: Corners) -> Geometry:
            return Geometry.of("LINE_STRIP", (*corners, corners[0]))

        def read(_metrics: Metrics) -> Outcome[Option[Geometry]]:
            return self.read(bpy.context).map(lambda found: found.map(lambda edit: outline(edit.corners)))

        def draw(geometry: Geometry, canvas: Canvas) -> None:
            canvas.draw(geometry, color=display_color(canvas.metrics.theme.user_interface.gizmo_primary))

        return (group(gizmos=(*points, cage)), Overlay(area=image_editors(self.shown), read=read, draw=draw, draw_type="POST_VIEW", triggers=self.triggers))

    def _held(self, context: bpy.types.Context) -> Outcome[Option[tuple[QuadEdit, Rect]]]:
        frame = context_member(context, bpy.types.Region).to_option().map(image_rect).filter(lambda rect: rect.width > 0.0 and rect.height > 0.0)
        return self.read(context).map(lambda found: found.map2(lambda edit, rect: (edit, rect), frame))

    def _transformed(self, state: tuple[QuadEdit, Rect], values: tuple[float, ...]) -> Outcome[None]:
        edit, frame = state
        pixels = _pixels(edit.corners, frame)
        original, target = _cage_matrix(pixels), Matrix(tuple(batched(values, 4, strict=True))).transposed()
        if target == original:
            return edit.write(edit.corners)
        moved_whole = all(target[row][:2] == original[row][:2] for row in range(2))
        return (
            frame_delta(original, target)
            .map(lambda delta: numpy.asarray(delta, dtype=numpy.float64))
            .bind(lambda change: edit.write(self._bounded((pixels @ change[:2, :2].T + change[:2, 3]) / (frame.width, frame.height), moved_whole=moved_whole)))
        )

    def _moved(self, index: int, state: tuple[QuadEdit, Rect], values: tuple[float, ...]) -> Outcome[None]:
        edit, frame = state
        if values == _corner(index, state):
            return edit.write(edit.corners)
        shares = numpy.array(edit.corners, dtype=numpy.float64)
        shares[index] = values[0] / frame.width, values[1] / frame.height
        return edit.write(self._bounded(shares, moved_whole=False))

    def _bounded(self, shares: NDArray[numpy.float64], *, moved_whole: bool) -> Corners:
        box = self.bounds
        if box is None:
            return _corners(shares)
        floor, ceiling = numpy.array((box.x, box.y)), numpy.array((box.right, box.top))
        least = shares.min(axis=0)
        offset = numpy.clip(least, floor, numpy.maximum(ceiling - numpy.ptp(shares, axis=0), floor)) - least if moved_whole else 0.0
        return _corners(numpy.clip(shares + offset, floor, ceiling))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PICKING]


def rectangle_picker[P: PickPoint](cursor: "rna_enums.WindowCursorItems", form: type[P], pick: Callable[[Call[P], Rect], Outcome[Answer]], shown: Condition | None = None) -> Operator[P]:
    """Returns an operator that waits for a click on the shown image and passes on the pixels around it, as a rectangle in frame shares."""

    @wraps(pick)
    def ran(call: Call[P]) -> Outcome[Answer]:
        return (
            ((RENDER_SHOWN if shown is None else shown) & _IN_WINDOW)
            .check(call.context)
            .bind(lambda _: combined(context_member(call.context, bpy.types.SpaceImageEditor), context_member(call.context, bpy.types.Region)).bind(partial(_picked, call.properties)))
            .bind(lambda rect: pick(call, rect))
        )

    return Operator(form=form, run=ran, invoke=Some(Pick(cursor=cursor)), seed=Some(lambda _properties, event, _identity: {"x": event.mouse_region_x, "y": event.mouse_region_y}))


def _picked(point: PickPoint, space: bpy.types.SpaceImageEditor, region: bpy.types.Region) -> Outcome[Rect]:
    across, up = region.view2d.region_to_view(point.x, point.y)
    zoom_x, zoom_y = space.zoom
    frame = image_rect(region)
    width, height = (round(frame.width / zoom_x), round(frame.height / zoom_y)) if min(zoom_x, zoom_y) > 0.0 else (0, 0)
    if space.image is None or min(width, height) <= 0 or not (0.0 <= across < 1.0 and 0.0 <= up < 1.0):
        return Error(Fault.of(Reason.ABSENT, space.image, member=(point.x, point.y)))
    column, row, reach = math.floor(across * width), math.floor(up * height), point.radius
    left, bottom = max(column - reach, 0) / width, max(row - reach, 0) / height
    return Ok(Rect(left, bottom, min(column + reach + 1, width) / width - left, min(row + reach + 1, height) / height - bottom))


# --- [CORNERS]


def _origin(state: tuple[QuadEdit, Rect]) -> tuple[float, float]:
    return state[1].x, state[1].y


def _corner(index: int, state: tuple[QuadEdit, Rect]) -> tuple[float, ...]:
    edit, frame = state
    x, y = edit.corners[index]
    return Vector((x * frame.width, y * frame.height, 0.0)).to_tuple()


def _cage(state: tuple[QuadEdit, Rect]) -> tuple[float, ...]:
    edit, frame = state
    return tuple(value for column in _cage_matrix(_pixels(edit.corners, frame)).transposed() for value in column)


def _corners(shares: Iterable[Iterable[float]], /) -> Corners:
    first, second, third, fourth = ((float(x), float(y)) for x, y in shares)
    return first, second, third, fourth


def _pixels(corners: Corners, frame: Rect) -> NDArray[numpy.float64]:
    return numpy.array(corners, dtype=numpy.float64) * (frame.width, frame.height)


def _cage_matrix(pixels: NDArray[numpy.float64]) -> Matrix:
    """Returns the frame a cage edits: centered on the corners, its axes the mean of the opposite edges."""
    top_left, top_right, bottom_right, bottom_left = pixels
    (across_x, across_y), (up_x, up_y) = (top_right - top_left + bottom_right - bottom_left) / 2.0, (top_left - bottom_left + top_right - bottom_right) / 2.0
    center_x, center_y = pixels.mean(axis=0)
    return Matrix(((across_x, up_x, 0.0, center_x), (across_y, up_y, 0.0, center_y), (0.0, 0.0, 1.0, 0.0), (0.0, 0.0, 0.0, 1.0)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HANDLE_SCALE", "Corners", "PickPoint", "QuadEdit", "QuadHandles", "rectangle_picker"]
