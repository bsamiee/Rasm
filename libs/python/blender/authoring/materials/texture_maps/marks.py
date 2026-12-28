"""What of a photograph is the surface, marked over it in an Image Editor: its four corners, a line somebody knows the length of, and the colors left out."""

from collections.abc import Callable, Generator, Iterable
from contextlib import ExitStack, nullcontext
from functools import partial
from pathlib import Path
from typing import Annotated, Final

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.addon import Addon
from rasm.addons.drawing.canvas import Canvas
from rasm.addons.drawing.overlays import Overlay
from rasm.addons.drawing.shaders import Geometry
from rasm.addons.gizmos import Gizmo, GizmoGroup, TargetHandler
from rasm.addons.layout.buttons import Button
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.rectangles import Rect
from rasm.addons.registration.declarations import Declarations
from rasm.addons.screens.arrangements import EditorState
from rasm.addons.screens.image_editor import image_editors, image_rect, show_image, shown_image, shows_image_type
from rasm.addons.screens.quads import Corners, QuadEdit, QuadHandles
from rasm.addons.theme import display_color
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.ids.references import IdReference
from rasm.image_data.pixels import write_pixels
from rasm.materials.designs.definitions import LIBRARY
from rasm.rasters.files.buffers import reduced
from rasm.rasters.files.images import read_display
from rasm.records.faults import combined, Outcome
from rasm.records.progress import continued, threaded
from rasm.records.transactions import commit
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.search import Appearance
from rasm.textures.photographs import SurfacePart

# --- [VALUES] ---------------------------------------------------------------------------

_SHOWN: Final = 2048
"""Pixels on the longer side of a photograph somebody marks."""

_PICTURE: Final = shows_image_type("IMAGE", "UV_TEST")
"""An image of a file or of this session alone."""

# --- [TYPES] ----------------------------------------------------------------------------


class PhotographColor(bpy.types.PropertyGroup):
    """Color of a photograph."""

    color: Annotated[tuple[float, float, float], bpy.props.FloatVectorProperty(name="Color", size=3, subtype="COLOR", options={"HIDDEN"})]
    share: Annotated[float, bpy.props.FloatProperty(name="Share", options={"HIDDEN"})]
    counts: Annotated[bool, bpy.props.BoolProperty(name="Counts", description="Belongs to the surface. Off leaves out what shows this color, as mortar, a car or the sky", default=True)]


def _points(points: tuple[tuple[float, float], ...], definition: bpy.props._PropertyDeferred, /) -> bpy.props._PropertyDeferred:
    """Declares a row of points on a photograph, each with two coordinates."""
    definition.keywords.update(size=(len(points), 2), default=points, min=0.0, max=1.0)
    return definition


class MarkedPhotograph:
    """What of a photograph is the surface."""

    corners: Annotated[
        Corners, _points(SurfacePart().corners, bpy.props.FloatVectorProperty(name="Surface", description="Corners of a rectangle on the surface", update=lambda held, _context: held.measure()))
    ]
    use_line: Annotated[
        bool,
        bpy.props.BoolProperty(
            name="Something Known", description="Lay a line over something whose size you know, such as one brick", options={"HIDDEN"}, update=lambda held, _context: held.measure()
        ),
    ]
    line: Annotated[
        tuple[tuple[float, float], tuple[float, float]],
        _points(((0.35, 0.5), (0.65, 0.5)), bpy.props.FloatVectorProperty(name="Line", options={"HIDDEN"}, update=lambda held, _context: held.measure())),
    ]
    length: Annotated[
        float,
        bpy.props.FloatProperty(
            name="Length",
            description="Length of the line on the surface, which gives the photograph its size",
            min=0.0,
            subtype="DISTANCE",
            options={"HIDDEN"},
            update=lambda held, _context: held.measure(),
        ),
    ]
    extent: Annotated[tuple[int, int], bpy.props.IntVectorProperty(name="Pixels", size=2, options={"HIDDEN"})]
    colors: Annotated["bpy.types.bpy_prop_collection_idprop[PhotographColor]", bpy.props.CollectionProperty(name="Colors", type=PhotographColor, options={"HIDDEN"})]

    @property
    def part(self) -> SurfacePart:
        """The surface, as a reader of the photograph takes it, its colors stated once one of them is left out."""
        colors = tuple(((red, green, blue), held.counts) for held in self.colors for red, green, blue in (held.color,))
        return SurfacePart(corners=_corners(self.corners), colors=() if all(counts for _, counts in colors) else colors)

    def spans(self, width: float, /) -> None:
        """Takes the width of the surface, once a line tells it."""
        raise NotImplementedError(width)

    def measure(self) -> None:
        """Works the width out where a line of known length lies on the surface."""
        (columns, rows), ((left, bottom), (right, top)) = self.extent, self.line
        known = self.use_line and self.length > 0.0 and columns and rows
        for width in self.part.width((columns, rows), ((left, bottom), (right, top)), self.length).to_option().to_list() if known else ():
            self.spans(width)

    def unmark(self) -> None:
        """Takes the whole photograph for the surface again."""
        self.corners, self.use_line = SurfacePart().corners, False
        self.colors.clear()


class Marking(msgspec.Struct, frozen=True, eq=False):
    """The photograph shown to be marked, with what finds its settings, wherever an undo has put them."""

    image: IdReference[bpy.types.Image]
    find: Callable[[], Outcome[MarkedPhotograph]]


class MarkChoice(bpy.types.PropertyGroup):
    """Photograph to mark, by its place among those of a material."""

    index: Annotated[int, bpy.props.IntProperty(name="Photograph", min=0, options={"HIDDEN"})]
    use_whole: Annotated[bool, bpy.props.BoolProperty(name="Whole Photograph", description="Take the whole photograph again, with every color", options={"HIDDEN", "SKIP_SAVE"})]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [COMMANDS]


def mark_photograph[P: MarkedPhotograph](addon: Addon, context: bpy.types.Context, file: Outcome[Path], find: Callable[[], Outcome[P]], /, *, whole: bool = False) -> Outcome[OperatorResult]:
    """Shows a photograph upright in an Image Editor, with handles on what `find` holds of it, or takes its marks away. The image is of this session, and no file saves it."""

    def pictured(codes: NDArray[numpy.uint8], name: str, scope: ExitStack, /) -> Outcome[bpy.types.Image]:
        rows, columns, _ = codes.shape
        share = min(1.0, _SHOWN / max(rows, columns))
        size = max(1, round(columns * share)), max(1, round(rows * share))
        small = reduced(codes, (0.0, 0.0, columns, rows), size).map(lambda held: numpy.divide(held, 255, dtype=numpy.float32))

        def filled(image: bpy.types.Image, /) -> Outcome[bpy.types.Image]:
            image.is_runtime_data = True
            return small.bind(partial(write_pixels, image)).map(lambda _: image)

        return build_id(bpy_call(name, bpy.data.images.new, name, *size), filled, scope)

    def brought(image: bpy.types.Image, /) -> Outcome[bpy.types.Image]:
        """Shows it in the largest Image Editor there is, or in the one Blender opens for renders."""
        editor = image_editors().largest(where=lambda at: not getattr(at.area.spaces.active, "is_render_viewer", False))
        open_one = editor.bind(EditorState(root=bpy.types.SpaceImageEditor, values={"image": image}).applied)
        return open_one.map(lambda _: image).or_else_with(lambda _: show_image(context, image))

    def marked(held: P, path: Path, codes: NDArray[numpy.uint8], /) -> Outcome[OperatorResult]:
        with ExitStack() as scope:
            shown = commit(pictured(codes, path.name, scope).bind(brought), scope)
        for image in shown.to_option().to_list():
            before, MARKING[addon][:] = tuple(MARKING[addon]), (Marking(IdReference.of(image), lambda: find().map(_marks_of)),)
            seq.iter(bpy.data.images.remove)(old for marking in before for old in marking.image.resolve().to_option().to_list())
            held.extent = image.size[0], image.size[1]
            held.measure()
        return shown.map(lambda _: Finished())

    if whole:
        return find().map(lambda held: held.unmark()).map(lambda _: Finished())
    return combined(find(), file, file.bind(read_display)).bind(marked)


def read_photograph_colors[P: MarkedPhotograph](addon: Addon, file: Outcome[Path], find: Callable[[], Outcome[P]], /) -> Generator[float, None, Outcome[OperatorResult]]:
    """Lists the colors of what is marked, by falling share, all of them counted."""

    def measuring(library: MaterialLibrary, path: Path, part: SurfacePart, /) -> Generator[float, None, Outcome[Appearance]]:
        yield 0.0
        return Appearance.of(library, path, part=part)

    def listed(seen: Appearance, /) -> Outcome[OperatorResult]:
        def filled(held: P, /) -> Outcome[OperatorResult]:
            held.colors.clear()
            for color, share in seen.shares.items():
                row = held.colors.add()
                row.color, row.share = color, share
            return Ok(Finished())

        return find().bind(filled)

    asked = combined(LIBRARY[addon](), file, find().map(lambda held: SurfacePart(corners=held.part.corners))).outcome
    return (yield from continued(asked, lambda row: threaded(measuring(*row)))).bind(listed)


# --- [HANDLES]


def _marks_of(held: MarkedPhotograph, /) -> MarkedPhotograph:
    """Takes settings for the marks among them."""
    return held


def _corners(rows: Iterable[Iterable[float]], /) -> Corners:
    first, second, third, fourth = ((float(x), float(y)) for x, y in rows)
    return first, second, third, fourth


def _marked(addon: Addon, context: bpy.types.Context, /) -> Outcome[Option[MarkedPhotograph]]:
    """Finds the settings of the photograph an Image Editor shows, none for any other picture."""
    shown = shown_image(context.space_data).map(IdReference.of)
    found = next((marking for marking in MARKING[addon] if shown == Some(marking.image)), None)
    return Ok(NOTHING) if found is None else found.find().map(Some)


def _quad(addon: Addon, context: bpy.types.Context, /) -> Outcome[Option[QuadEdit]]:
    def placed(held: MarkedPhotograph, corners: Corners, /) -> Outcome[None]:
        return bpy_call(held, setattr, held, "corners", corners)

    return _marked(addon, context).map(lambda found: found.map(lambda held: QuadEdit(corners=held.part.corners, write=partial(placed, held))))


def _lined(addon: Addon, context: bpy.types.Context, /) -> Outcome[Option[tuple[MarkedPhotograph, Rect]]]:
    """The line on the shown photograph, with where that lies in its editor."""
    region = context.region
    frame = Rect(0.0, 0.0, 0.0, 0.0) if region is None else image_rect(region)
    return _marked(addon, context).map(lambda found: found.filter(lambda held: held.use_line and frame.width > 0.0 and frame.height > 0.0).map(lambda held: (held, frame)))


def _end(place: int, state: tuple[MarkedPhotograph, Rect], /) -> tuple[float, ...]:
    held, frame = state
    x, y = held.line[place]
    return x * frame.width, y * frame.height, 0.0


def _drawn(place: int, state: tuple[MarkedPhotograph, Rect], values: tuple[float, ...], /) -> Outcome[None]:
    held, frame = state
    ends = [tuple(end) for end in held.line]
    ends[place] = min(1.0, max(0.0, values[0] / frame.width)), min(1.0, max(0.0, values[1] / frame.height))
    return bpy_call(held, setattr, held, "line", tuple(ends))


def _draw_line(state: tuple[MarkedPhotograph, Rect], canvas: Canvas, /) -> None:
    """Draws the line with its length beside it."""
    held, frame = state
    (left, bottom), (right, top) = held.line
    ink, scene = display_color(canvas.metrics.theme.user_interface.gizmo_secondary), bpy.context.scene
    canvas.draw(Geometry.of("LINES", ((left, bottom), (right, top)), width=2.0), within=frame, color=ink)
    if held.length > 0.0 and scene is not None:
        units = scene.unit_settings
        text = bpy.utils.units.to_string(units.system, "LENGTH", held.length * units.scale_length, split_unit=units.use_separate)
        canvas.text(text, frame.at((left + right) / 2.0, (bottom + top) / 2.0), color=ink, anchor=(0.5, -0.5))


# --- [PANEL]


def draw_marks(layout: bpy.types.UILayout, context: bpy.types.Context, addon: Addon, held: MarkedPhotograph, mark: OperatorCall, colors: OperatorCall, /) -> None:
    """Draws the buttons that mark a photograph and read its colors, the line of known length, and each color to leave out or count."""
    row = layout.row(align=True)
    Button(mark, text="Mark the Surface").draw(row, context, addon)
    if held.part.corners != SurfacePart().corners or held.use_line or len(held.colors):
        Button(msgspec.structs.replace(mark, values={**mark.values, "use_whole": True}), text="", icon="X").draw(row, context, addon)
    layout.prop(held, "use_line")
    if held.use_line:
        layout.prop(held, "length")
    Button(colors, text="Read Its Colors" if len(held.colors) else "Leave Out Colors").draw(layout, context, addon)
    grid = layout.grid_flow(row_major=True, columns=2, even_columns=True)
    for color in held.colors:
        cell = grid.row(align=True)
        cell.use_property_split = False
        cell.prop(color, "color", text="")
        cell.prop(color, "counts", text=f"{color.share:.0%}", translate=False)


# --- [COMPOSITION] ----------------------------------------------------------------------

MARKING: Final = Resource[list[Marking]](made=lambda _: nullcontext([]), renewed=lambda _: [])
"""The photograph shown to be marked in this session, none once another file opens."""

MARKS: Final[Declarations] = (
    MARKING,
    QuadHandles(key="photograph_corners", read=_quad, corners=True, bounds=Rect(0.0, 0.0, 1.0, 1.0), condition=_PICTURE, triggers=(bpy.types.Image,)),
    GizmoGroup(
        key="photograph_line",
        space="IMAGE_EDITOR",
        read=_lined,
        condition=_PICTURE,
        gizmos=tuple(Gizmo.point(TargetHandler(get=partial(_end, place), set=partial(_drawn, place)), origin=lambda state: (state[1].x, state[1].y)) for place in range(2)),
    ),
    Overlay(area=image_editors(_PICTURE), read=_lined, draw=_draw_line),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
