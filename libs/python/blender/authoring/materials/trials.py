"""The materials found, as a row of pictures in the 3D View: resting on one tries it on the active object, and a press gives it to the object.

A trial is drawn over what the view shows. It touches no data-block, so no undo step holds it, no file saves it and nothing has to be put back.
"""

from collections.abc import Generator, Iterator
from contextlib import nullcontext
from dataclasses import dataclass, field
from functools import partial
import math
from pathlib import Path
from typing import Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import gpu
from mathutils import Matrix
import msgspec
import numpy

from rasm.addons.addon import Addon
from rasm.addons.drawing.canvas import Canvas, Widget
from rasm.addons.drawing.overlays import Overlay
from rasm.addons.drawing.shaders import TexturedTriangles
from rasm.addons.drawing.textures import repeating_texture, uploaded
from rasm.addons.gizmos import Gizmo, GizmoGroup, GizmoShape
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.rectangles import Rect
from rasm.addons.registration.declarations import Declarations
from rasm.addons.screens.areas import AreaQuery, AreaRef
from rasm.addons.theme import display_color
from rasm.datablocks.evaluation.geometry import evaluated_mesh
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.descriptors import member_values
from rasm.datablocks.rna.values import length_scale
from rasm.materials.designs.materials import MaterialDesign
from rasm.materials.gallery import GALLERY, material_title, OwnMaterial, PAGE, place_found_material, QUERY
from rasm.rasters.files.buffers import rgba
from rasm.records.faults import Fault, Outcome, present, Reason
from rasm.records.progress import continued
from rasm.textures.materials.designs import Design
from rasm.textures.materials.listing import Plane
from rasm.textures.materials.search import Look, Match
from rasm.textures.materials.texture_sets import read_plane

# --- [VALUES] ---------------------------------------------------------------------------

_VIEWS: Final = AreaQuery(space=bpy.types.SpaceView3D)
_SIDES: Final = (2.0, 4.0)
"""Least and usual side of a picture in the view, in heights of a button."""

_LAMP: Final = numpy.array((0.36, -0.48, 0.8), numpy.float32)
"""Where the plain light of a trial comes from, the front left of an upright building and above."""

_STEEP: Final = math.sqrt(0.5)
"""Rise of a normal from which a face counts as a floor or a ceiling."""

_PLAYED: Final = 0.25
"""Seconds between two looks whether an animation still plays."""

# --- [TYPES] ----------------------------------------------------------------------------


class _Laid(msgspec.Struct, frozen=True, eq=False):
    """A material as a trial shows it, its picture repeated after so many meters to the right and up."""

    picture: gpu.types.GPUTexture
    span: tuple[float, float]


class _Row(msgspec.Struct, frozen=True, eq=False):
    """The pictures one view has room for, each with where it stands, and what is said over them."""

    cells: tuple[tuple[Rect, gpu.types.GPUTexture | None], ...]
    text: str


@dataclass(slots=True, eq=False)
class MaterialTrials:
    """The picture under the pointer and what it shows on the objects that would wear it."""

    addon: Addon
    match: Match | None = None
    message: str = ""
    _at: AreaRef | None = None
    _laid: _Laid | None = None
    _stood: tuple[tuple[IdReference[bpy.types.Object], int], ...] = ()
    _faces: tuple[tuple[IdReference[bpy.types.Object], TexturedTriangles], ...] = ()
    _pictures: dict[int, tuple[object, int, gpu.types.GPUTexture | None]] = field(default_factory=dict)
    _course: Iterator[float] = field(default_factory=lambda: iter(()))

    # --- [TRYING]

    def hover(self, at: AreaRef, place: int | None, /) -> Outcome[None]:
        """Tries the picture the pointer came to, or shows the objects as they are once it left, but for a view it left for another one."""
        if place is None and self._at not in {None, at}:
            return Ok(None)
        gallery = GALLERY[self.addon]
        page = QUERY.read(self.addon, bpy.context).map(lambda query: gallery.page(query.page)).default_value(())
        gallery.given = None
        self.match = None if place is None else next((match for _, match in page[place : place + 1]), None)
        self.message, self._at, self._laid, self._faces = "", at, None, ()
        self._course = iter(()) if self.match is None else self._trying(self.match)
        self.addon.scheduler.repeat(self._advance, persistent=False)
        _VIEWS.redraw()
        return Ok(None)

    def follow(self, depsgraph: bpy.types.Depsgraph, /) -> Outcome[None]:
        """Has the objects of a trial read again once one has another shape or slot, or others would wear the material. One that moves takes its faces along."""
        if self._laid is not None and GALLERY[self.addon].given is None:
            shaped = {IdReference.of(item) for update in depsgraph.updates if update.is_updated_geometry and isinstance(item := update.id, bpy.types.Object)}
            if any(reference in shaped for reference, _ in self._stood) or self._stood != tuple(map(_standing, self._items())):
                self.addon.scheduler.repeat(self._refaced, persistent=False)
        return Ok(None)

    def _refaced(self) -> Outcome[float | None]:
        """Reads the objects, after an animation that may change them at every frame."""
        if self.addon.scheduler.playing:
            return Ok(_PLAYED)
        self._faces = self.addon.log.to_option(self._worn()).default_value(())
        _VIEWS.redraw()
        return Ok(None)

    def _advance(self) -> Outcome[float | None]:
        return Ok(None if next(self._course, None) is None else 0.0)

    def _trying(self, match: Match, /) -> Generator[float]:
        """Reads the objects, then the material, and shows them together. What cannot be tried is said over the pictures."""
        yield 0.0
        faces = self._worn()
        yield 0.1
        shown = (yield from self._look(match)).bind(_repeated)
        self._faces, self._laid = faces.default_value(()), shown.to_option().to_optional()
        self.message = next((outcome.error[0].message for outcome in (faces, shown) if isinstance(outcome, Error)), "")
        _VIEWS.redraw()

    def _look(self, match: Match, /) -> Generator[float, None, Outcome[Look]]:
        """Finds what a material shows at its real size, a layer over the design the active object wears."""
        if match.layer is not None:
            return (yield from continued(self._layered(match, match.layer), Look.of))
        if match.look is not None and all(match.look.extent):
            return Ok(match.look)
        if match.text is None:
            return Error(Fault.of(Reason.ABSENT, match.title, member="known size. Press to see it"))
        return (yield from continued(match.design(), Look.of))

    def _layered(self, match: Match, place: str, /) -> Outcome[Design]:
        with self._context():
            worn = MaterialDesign.active(bpy.context).bind(lambda held: held.repeating(match.library))
        return worn.bind(lambda design: match.design().bind(lambda layer: design.edited({place: layer})))

    # --- [OBJECTS]

    def _context(self) -> "nullcontext[None] | bpy.types.ContextTempOverride":
        """The view the pointer is in, as nothing else says which scene is meant."""
        found = option.of_optional(self._at).bind(AreaRef.resolve)
        return found.map(lambda at: at.override).default_with(nullcontext)

    def _items(self) -> tuple[bpy.types.Object, ...]:
        """The objects a press would give the material to: the active one, and the others selected but for a layer, which goes over the design of the active one."""
        with self._context():
            active, layered = bpy.context.active_object, self.match is not None and self.match.layer is not None
            others = () if layered else (item for item in bpy.context.selected_objects if item != active and hasattr(item.data, "materials"))
            return () if active is None else (active, *others)

    def _worn(self) -> Outcome[tuple[tuple[IdReference[bpy.types.Object], TexturedTriangles], ...]]:
        """Reads the faces a press would give the material to, as the view shows them."""
        items = self._items()
        self._stood = tuple(map(_standing, items))
        with self._context():
            graph, unit = bpy.context.evaluated_depsgraph_get(), length_scale(bpy.context.scene)

            def read(item: bpy.types.Object, /) -> Outcome[tuple[IdReference[bpy.types.Object], TexturedTriangles]]:
                with evaluated_mesh(item, graph) as mesh:
                    return mesh.map(lambda held: (IdReference.of(item), _faces(item, held, unit)))

            worn = present(bpy.context, "active object", next(iter(items), None)).bind(read)
            return worn.map(lambda first: (first, *(held for item in items[1:] for held in read(item).to_option().to_list())))

    # --- [DRAWING]

    def shown(self, context: bpy.types.Context, /) -> Outcome[Option[tuple[_Laid, tuple[tuple[Matrix, TexturedTriangles], ...]]]]:
        """What the trial lays over the objects, none once a press gave the material or the view with the pointer closed."""
        laid, stands = self._laid, option.of_optional(self._at).bind(AreaRef.resolve).is_some()
        if laid is None or not stands or GALLERY[self.addon].given is not None or not _is_open(self.addon, context):
            return Ok(NOTHING)
        items = IdReference.live(reference for reference, _ in self._faces)
        return Ok(Some((laid, tuple((items[reference].matrix_world.copy(), faces) for reference, faces in self._faces if reference in items))))

    def row(self, context: bpy.types.Context, /) -> Outcome[Option[_Row]]:
        """The pictures of the page shown, as many as a view has room for."""
        cells, gallery = _cells(self.addon, context), GALLERY[self.addon]
        if not cells:
            return Ok(NOTHING)
        page = QUERY.read(self.addon, context).map(lambda query: gallery.page(query.page)).default_value(())
        text = "" if self.match is None else ". ".join(filter(None, (material_title(self.match), self.message)))
        return Ok(Some(_Row(tuple((rect, self._picture(index, match)) for rect, (index, match) in zip(cells, page, strict=False)), text)))

    def _picture(self, index: int, match: Match, /) -> gpu.types.GPUTexture | None:
        """Brings the picture the panel shows of a material to the GPU, once for each change and in place of the one that stood there on another page. Blender renders those of the open file anew without a word."""
        preview = GALLERY[self.addon].preview(index, match)
        if preview is None or not all(preview.image_size):
            return None
        (columns, rows), key, held = preview.image_size, GALLERY[self.addon].key(match), self._pictures.get(index % PAGE)
        if held is None or held[0] != key or isinstance(match.entry, OwnMaterial):
            codes = numpy.empty(rows * columns, numpy.int32)
            preview.image_pixels.foreach_get(codes)
            stamp = key, hash(codes.tobytes()) if isinstance(match.entry, OwnMaterial) else 0
            if held is None or held[:2] != stamp:
                plane = numpy.ascontiguousarray(codes.view(numpy.uint8).reshape(rows, columns, 4)[::-1])
                held = self._pictures[index % PAGE] = *stamp, self.addon.log.to_option(uploaded(plane)).to_optional()
        return held[2]


class MaterialTrialRow(msgspec.Struct, frozen=True):
    """The pictures the finder shows, in every 3D View too, where resting on one tries it."""

    @staticmethod
    def declarations(addon: Addon, /) -> Declarations:
        """Registers a gizmo for each picture of a page, and what is drawn under them and over the objects."""
        picture = GizmoShape(key="material_picture", primitive="TRIS", vertices=((0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 0.0), (1.0, 1.0), (0.0, 1.0)))
        gizmos = tuple(
            Gizmo(kind=picture, matrix=partial(_placed, place), target=(OperatorCall(place_found_material, {"index": place}),), properties={"use_draw_scale": False}, colors=_veiled)
            for place in range(PAGE)
        )

        return (
            TRIALS,
            Overlay(area=_VIEWS, read=lambda held, context: TRIALS[held].shown(context), draw=_draw_trial, draw_type="POST_VIEW", respect_overlays=False),
            Overlay(area=_VIEWS, read=lambda held, context: TRIALS[held].row(context), draw=_draw_row, respect_overlays=False),
            GizmoGroup(key="material_trials", space="VIEW_3D", gizmos=gizmos, read=_row_cells, highlighted=lambda held, at, place: TRIALS[held].hover(at, place)),
            Handler(bpy.app.handlers.depsgraph_update_post, lambda _scene, depsgraph: TRIALS[addon].follow(depsgraph)),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _standing(item: bpy.types.Object, /) -> tuple[IdReference[bpy.types.Object], int]:
    """An object with the slot a press gives a material to."""
    return IdReference.of(item), item.active_material_index or 0


def _is_open(addon: Addon, context: bpy.types.Context, /) -> bool:
    """Whether the finder stands open and offers its pictures in the view, to an object that can wear one. Whoever models, paints or poses has the view for that alone."""
    item, space = context.active_object, context.space_data
    wears = item is not None and item.mode == "OBJECT" and hasattr(item.data, "materials") and isinstance(space, bpy.types.SpaceView3D) and space.show_gizmo
    return wears and QUERY.read(addon, context).map(lambda query: query.show and query.use_trials).default_value(value=False)


def _cells(addon: Addon, context: bpy.types.Context, /) -> tuple[Rect, ...]:
    """Places the pictures side by side along the lower edge of a view, clear of the regions that lie over it and of the settings of the last command, smaller in a narrow one and fewer where they would get too small to tell apart."""
    area, region = context.area, context.region
    count = min(PAGE, len(GALLERY[addon].found))
    if area is None or region is None or not count or not _is_open(addon, context):
        return ()
    canvas = Canvas.of(area, region)
    unit, whole = float(canvas.metrics.unit), canvas.extent
    left = max((whole.x, *(float(held.x + held.width - region.x) for held in area.regions if held.type == "HUD" and min(held.width, held.height) > 1)))
    extent = Rect(left, whole.y, max(0.0, whole.right - left), whole.height)
    least, usual = (side * unit for side in _SIDES)
    gap = unit / 8.0
    shown = min(count, int((extent.width - unit) / (least + gap)))
    side = min(usual, (extent.width - unit) / max(1, shown) - gap)
    first = extent.x + (extent.width - shown * (side + gap) + gap) / 2.0
    return tuple(Rect(first + place * (side + gap), extent.y + unit / 2.0, side, side) for place in range(shown))


def _row_cells(addon: Addon, context: bpy.types.Context, /) -> Outcome[Option[tuple[Rect, ...]]]:
    cells = _cells(addon, context)
    return Ok(Some(cells) if cells else NOTHING)


def _placed(place: int, cells: tuple[Rect, ...], /) -> Outcome[Option[Matrix]]:
    """Where the picture at a place stands, none past those a view has room for."""
    return Ok(option.of_optional(next(iter(cells[place : place + 1]), None)).map(lambda rect: Matrix.Translation((rect.x, rect.y, 0.0)) @ Matrix.Diagonal((rect.width, rect.height, 1.0, 1.0))))


def _faces(item: bpy.types.Object, mesh: bpy.types.Mesh, unit: float, /) -> TexturedTriangles:
    """Reads the faces of the active slot, or all of an object without one, with places on them as a pattern runs there: right of whoever faces a wall and up, and along X and Y on a floor. An object scaled to nothing along an axis is read as the flat thing it is."""
    mesh.calc_loop_triangles()
    points, corners = (member_values(mesh, "loop_triangles", member, numpy.int32) for member in ("vertices", "loops"))
    slots = numpy.clip(member_values(mesh, "loop_triangles", "material_index", numpy.int32), 0, max(0, len(item.material_slots) - 1))
    worn = slots == (item.active_material_index or 0) if len(item.material_slots) else numpy.ones(len(points), numpy.bool)
    turn, whole = (numpy.asarray(matrix, numpy.float32) for matrix in (item.matrix_world.to_quaternion().to_matrix(), item.matrix_world.to_3x3()))
    corner_points = member_values(mesh, "vertices", "co", numpy.float32)[points[worn]]
    meters, normal = corner_points @ (unit * turn.T @ whole).T, numpy.cross(numpy.roll(whole, -1, axis=1), numpy.roll(whole, -2, axis=1), axis=0)
    side = -1.0 if whole[:, 0] @ normal[:, 0] < 0.0 else 1.0
    normals = numpy.cross(meters[:, 1] - meters[:, 0], meters[:, 2] - meters[:, 0]) * side
    normals /= numpy.maximum(numpy.linalg.vector_norm(normals, axis=1, keepdims=True), numpy.finfo(numpy.float32).tiny)
    level = numpy.abs(normals[:, 2]) > _STEEP
    right = numpy.stack((-normals[:, 1], normals[:, 0]), axis=1) / numpy.maximum(numpy.linalg.vector_norm(normals[:, :2], axis=1, keepdims=True), numpy.finfo(numpy.float32).tiny)
    walls = numpy.stack((numpy.einsum("tck,tk->tc", meters[..., :2], right), meters[..., 2]), axis=2)
    facing = member_values(mesh, "corner_normals", "vector", numpy.float32)[corners[worn]] @ (side * normal).T
    facing /= numpy.maximum(numpy.linalg.vector_norm(facing, axis=2, keepdims=True), numpy.finfo(numpy.float32).tiny)
    return TexturedTriangles(
        positions=corner_points.reshape(-1, 3), texture_coordinates=numpy.where(level[:, None, None], meters[..., :2], walls).reshape(-1, 2), light=(0.35 + 0.325 * (1.0 + facing @ _LAMP)).reshape(-1)
    )


def _repeated(look: Look, /) -> Outcome[_Laid]:
    """Brings the picture of a material to the GPU for faces to repeat it."""

    def pictured(plane: Plane, /) -> Outcome[_Laid]:
        return repeating_texture(rgba(plane)).map(lambda texture: _Laid(texture, look.extent))

    return read_plane(look.picture, color=True).bind(pictured) if isinstance(look.picture, Path) else pictured(look.picture)


def _draw_trial(state: tuple[_Laid, tuple[tuple[Matrix, TexturedTriangles], ...]], canvas: Canvas, /) -> None:
    laid, items = state
    for matrix, faces in items:
        canvas.draw_textured_triangles(faces, laid.picture, matrix=matrix, span=laid.span)


def _veiled(ui: bpy.types.ThemeUserInterface, /) -> tuple[tuple[float, float, float, float], tuple[float, float, float, float]]:
    """Nothing over a picture, and a veil over the one under the pointer."""
    red, green, blue, _ = display_color(ui.gizmo_hi)
    return (red, green, blue, 0.0), (red, green, blue, 0.2)


def _draw_row(row: _Row, canvas: Canvas, /) -> None:
    """Draws the pictures, and over them the name of the one under the pointer or why it cannot be tried."""
    for rect, texture in row.cells:
        if texture is None:
            canvas.checkered(rect)
        else:
            canvas.image(texture, rect)
    if row.text:
        unit, first, last = canvas.metrics.unit, row.cells[0][0], row.cells[-1][0]
        width = min(canvas.text_size(row.text)[0] + unit, canvas.extent.width)
        middle = (first.x + last.right) / 2.0
        canvas.boxes(Widget(rect=Rect(middle - width / 2.0, first.top + unit / 4.0, width, float(unit)), text=row.text, role=canvas.metrics.theme.user_interface.wcol_tooltip))


# --- [COMPOSITION] ----------------------------------------------------------------------

TRIALS: Final = Resource[MaterialTrials](made=lambda addon: nullcontext(MaterialTrials(addon)), renewed=lambda trials: MaterialTrials(trials.addon))
"""The trial of each enabled extension, a new one for each open file."""

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
