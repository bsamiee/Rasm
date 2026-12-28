"""What stages read from the file: images, attributes painted on a mesh, and curves drawn over it."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import pairwise
from pathlib import Path
from typing import Annotated, Final, final, Self

import bpy
from expression import Error, identity, Ok, option
from mathutils import Matrix
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.evaluation.depsgraph import evaluated_depsgraph
from rasm.datablocks.evaluation.geometry import Geometry, GeometryComponent
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.ids.ownership import Persistence
from rasm.datablocks.rna.values import length_scale
from rasm.image_data.images import read_image
from rasm.image_data.pixels import write_pixels
from rasm.materials.baking.positions import evaluate_as_rendered
from rasm.nodes.expressions.values import combine_transform, Expr
from rasm.nodes.geometry.evaluation import attach_modifier
from rasm.nodes.geometry.fields import named_attribute, object_geometry
from rasm.nodes.groups.definitions import node_group, NodeGroup
from rasm.records.faults import Fault, Outcome, present, Reason
from rasm.records.names import label
from rasm.textures.materials.listing import Plane

# --- [VALUES] ---------------------------------------------------------------------------

WAYPOINT: Final = "field_waypoint"
DRAWN: Final = (bpy.types.Curve, bpy.types.Curves, bpy.types.GreasePencil)
_OUTWARD: Final = "outward"

# --- [TYPES] ----------------------------------------------------------------------------


@final
class DrawnObject(msgspec.Struct, frozen=True):
    """Object whose curves are strokes.

    - `item`: Curve, hair curves or Grease Pencil object
    - `relative`: Whether the strokes take their coordinates from the object that wears the design, wherever they stand themselves
    """

    item: bpy.types.Object
    relative: bool = False


@final
class MarkedEdges(msgspec.Struct, frozen=True):
    """Edges marked on the mesh that wears a design, for strokes to run along wherever the mesh changes.

    - `name`: Attribute of the edges, which marks those where it is true or above 0. `uv_seam`, `sharp_edge` and `crease_edge` are Blender's own
    - `width`: Meters across the stroke, a bare line at 0
    - `ends`: Meters a run of edges leaves free at both ends, first at the one toward the lower X, Y or Z
    """

    name: str
    width: float = 0.0
    ends: tuple[float, float] = (0.0, 0.0)


type Drawn = DrawnObject | MarkedEdges
"""Strokes a design reads."""


def read_plane(image: bpy.types.Image, /) -> Outcome[Plane]:
    """Reads the pixels an image shows, colors in linear Rec.709 and data as it is."""
    return read_image(image, PyOpenColorIO.GetCurrentConfig(), working="lin_rec709").map(lambda file: file.pixels)


class Receiver(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Object a design is formed over, a plane that repeats where nothing is stated.

    - `item`: The object, whose nearest face a drawn curve lies on
    - `frame`: Matrix from the world to the space the design is formed in, in meters
    - `unit`: Meters of one length of the scene
    - `painted`: Plane of what is painted on it under a name, the name itself for a file, `None` where nothing is
    - `pixels`: How an image is read whose pixels stand in no file
    - `strokes`: How the places along strokes are read
    """

    item: bpy.types.Object | None = None
    frame: NDArray[numpy.float64] = msgspec.field(default_factory=lambda: numpy.eye(4))
    unit: float = 1.0
    painted: Callable[[str], Plane | str | None] = dict[str, Plane]().get
    pixels: Callable[[bpy.types.Image], Outcome[Plane]] = read_plane
    strokes: Callable[[Drawn], Outcome[tuple[Mapping[str, object], ...] | None]] | None = None

    @classmethod
    def plane(cls) -> Self:
        """The plane that repeats, in the axes and units of the scene."""
        unit = length_scale(bpy.context.scene)
        return cls(frame=numpy.diag((unit, unit, unit, 1.0)), unit=unit)

    @classmethod
    def filed(cls, item: bpy.types.Object, /) -> Self:
        """What a file states of an object: its attributes by their names, and strokes in its own axes in meters, as the next object to wear the design takes them."""
        unit, world = length_scale(bpy.context.scene), item.matrix_world
        stands = numpy.array(Matrix.LocRotScale(world.translation[:], world.to_quaternion(), None).inverted(), numpy.float64)
        return cls(item=item, frame=numpy.diag((unit, unit, unit, 1.0)) @ stands, unit=unit, painted=str)


class _Place(msgspec.Struct, frozen=True, rename={"before": "from"}):
    """One place along a stroke as a design states it."""

    position: tuple[float, float, float]
    before: int = numpy.iinfo(numpy.uint32).max
    width: float = 0.0
    smoothness: float = 0.0


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [IMAGES]


def picture_of(source: bpy.types.Image | str, folder: Path, receiver: Receiver | None, /) -> Outcome[object]:
    """States a picture by its file, by its pixels or by the plane of the attribute it names, `None` for an attribute the receiver lacks.

    Without a receiver an attribute stays a name.

    Returns:
        A path from the folder, a name or a plane, or the fault of an image that cannot be read.
    """
    match source:
        case str():
            return Ok(source if receiver is None else receiver.painted(source))
        case image if image.source == "FILE" and image.type != "MULTILAYER" and image.filepath and not (image.is_dirty or image.packed_files or image.is_multiview):
            file = Path(bpy.path.abspath(image.filepath, library=image.library)).absolute()
            return Ok(str(file.relative_to(folder) if file.is_relative_to(folder) else file)) if file.is_file() else (receiver or Receiver()).pixels(image)
        case image:
            return (receiver or Receiver()).pixels(image)


def open_picture(path: str, plane: Plane | None, folder: Path, name: str, scope: ExitStack, /, *, data: bool) -> Outcome[bpy.types.Image | str]:
    """Opens a picture a design states as an image, a path that names no file standing for an attribute of the mesh."""
    file = folder / path

    def kept(image: bpy.types.Image, /) -> Outcome[bpy.types.Image]:
        if data and not image.colorspace_settings.is_data:
            image.colorspace_settings.is_data = True
        return Ok(image)

    if plane is not None:
        rows, columns = plane.shape[:2]
        pixels = numpy.ascontiguousarray(plane.reshape(rows, columns, -1), numpy.float32)
        made = bpy_call(name, bpy.data.images.new, name, columns, rows, alpha=pixels.shape[-1] > 3, float_buffer=True)
        return build_id(made, lambda image: kept(image).bind(lambda _: write_pixels(image, pixels)).bind(lambda _: bpy_call(image, image.pack)).map(lambda _: image), scope)
    return bpy_call(file, bpy.data.images.load, str(file), check_existing=True).bind(kept) if path and file.is_file() else Ok(path)


# --- [STROKES]


@node_group(bpy.types.GeometryNodeTree)
def _strokes(source: Annotated[Expr, bpy.types.NodeSocketObject]) -> Annotated[Expr, bpy.types.NodeSocketGeometry]:
    """Every curve and Grease Pencil stroke of an object as the points Blender draws it through, in the world."""
    whole, shape = object_geometry(source, combine_transform()), bpy.types.NodeSocketGeometry
    inked = Expr(kind=bpy.types.GeometryNodeGreasePencilToCurves, inputs=(("Grease Pencil", whole), ("Layers as Instances", False)), socket="Curves", socket_type=shape)
    return Expr(kind=bpy.types.GeometryNodeResampleCurve, inputs=(("Curve", Expr.of(bpy.types.GeometryNodeJoinGeometry, (whole, inked))), ("Mode", "Evaluated")), socket="Curve", socket_type=shape)


@node_group(bpy.types.GeometryNodeTree)
def _marked(source: Annotated[Expr, bpy.types.NodeSocketObject], name: Annotated[Expr, bpy.types.NodeSocketString]) -> Annotated[Expr, bpy.types.NodeSocketGeometry]:
    """Each run of the edges marked under a name on an object as a curve in the world, facing out between the faces it joins."""
    normal, shape = Expr.of(bpy.types.GeometryNodeInputNormal, socket="Normal", socket_type=bpy.types.NodeSocketVector), bpy.types.NodeSocketGeometry
    faced = Expr.of(bpy.types.GeometryNodeStoreNamedAttribute, object_geometry(source, combine_transform()), None, _OUTWARD, normal, domain="POINT")
    return Expr.of(bpy.types.GeometryNodeMeshToCurve, faced, named_attribute(name, bpy.types.NodeSocketBool), socket="Curve", socket_type=shape, mode="EDGES")


def _curves(group: NodeGroup, inputs: Mapping[str, bpy.types.ID | str], namespace: str, /) -> Outcome[GeometryComponent | None]:
    """Evaluates the curves a node group makes in a scene of its own, none where it makes none."""
    with ExitStack() as scratch:
        scene = bpy.data.scenes.new(".strokes")
        scratch.callback(bpy.data.scenes.remove, scene)
        holder = bpy.data.objects.new(".strokes", bpy.data.pointclouds.new(".strokes"))
        scratch.callback(bpy.data.batch_remove, ids=(holder, holder.data))
        scene.collection.objects.link(holder)
        return (
            attach_modifier(msgspec.structs.replace(group, saved=Persistence.RUNTIME, single=False), holder, namespace, inputs, scope=scratch)
            .bind(lambda _: evaluated_depsgraph(scene.view_layers[0]))
            .bind(lambda graph: Geometry.of(holder, graph, attributes=("position", "radius", "opacity", "cyclic", _OUTWARD), components=("CURVE",)))
            .map(lambda held: option.of_optional(held.components.get("CURVE")).filter(lambda drawn: "position" in drawn.attributes).to_optional())
        )


def read_strokes(source: Drawn, receiver: Receiver, namespace: str, /) -> Outcome[tuple[Mapping[str, object], ...] | None]:
    """States what is drawn on an object, or along edges marked on the one a design is formed over, as places along strokes, in meters in the space the design is formed in.

    Curves, Bézier and NURBS paths and Grease Pencil are read as Blender evaluates them, modifiers included, and a mesh as it renders.
    Half the width of a curve is its radius, times its bevel depth where it has one, and the pressure is the opacity.

    Returns:
        One record per place, `None` for edges nobody marked there, or a fault for an object that draws no curve.
    """

    def marked(item: bpy.types.Object, edges: MarkedEdges, /) -> Outcome[GeometryComponent | None]:
        with ExitStack() as scope:
            evaluate_as_rendered(scope, bpy.context, item)
            return _curves(_marked.group, {"source": item, "name": edges.name}, namespace)

    match source:
        case MarkedEdges() as edges:
            held = Ok(None) if receiver.item is None else bpy_call(receiver.item, marked, receiver.item, edges).bind(identity)
            return held.map(lambda curves: None if curves is None else _along(edges, receiver, curves))
        case DrawnObject(item, relative):
            drawn = _curves(_strokes.group, {"source": item}, namespace).bind(partial(present, item, "drawn curves"))
            return drawn.map(lambda curves: _drawn(item, receiver, curves, relative=relative))


def _drawn(source: bpy.types.Object, receiver: Receiver, curves: GeometryComponent, /, *, relative: bool) -> tuple[Mapping[str, object], ...]:
    """States drawn curves. `relative` takes their coordinates as they are, for strokes that belong to the design and to no place in the world."""
    world = numpy.array(source.matrix_world, numpy.float64)
    unit = float(numpy.cbrt(abs(numpy.linalg.det(receiver.frame[:3, :3]))))
    frame = numpy.diag((unit, unit, unit, 1.0)) @ numpy.linalg.inv(world) if relative else receiver.frame
    places, offsets = _placed(curves, frame), numpy.asarray(curves.offsets)
    stretch = float(numpy.cbrt(abs(numpy.linalg.det((frame @ world)[:3, :3]))))
    depth = source.data.bevel_depth if isinstance(source.data, bpy.types.Curve) else 0.0
    width, pressure = _column(curves, "radius", 1.0, len(places)) * (depth or 1.0) * stretch, numpy.clip(_column(curves, "opacity", 1.0, len(places)), 0.0, 1.0)
    return _stated(numpy.c_[places, width, _facing(receiver, places), pressure], offsets, _column(curves, "cyclic", 0.0, len(offsets) - 1))


def _along(edges: MarkedEdges, receiver: Receiver, curves: GeometryComponent, /) -> tuple[Mapping[str, object], ...] | None:
    """States runs of marked edges, a loop whole and any other without its two ends, `None` where those take all of them."""
    offsets, normals = numpy.asarray(curves.offsets), numpy.asarray(curves.attributes[_OUTWARD].values, numpy.float64) @ receiver.frame[:3, :3].T
    facing = normals / numpy.maximum(numpy.linalg.vector_norm(normals, axis=1, keepdims=True), numpy.finfo(numpy.float32).tiny)
    places, closed = numpy.c_[_placed(curves, receiver.frame), numpy.full(len(facing), edges.width / 2.0), facing, numpy.ones(len(facing))], _column(curves, "cyclic", 0.0, len(offsets) - 1)
    runs = tuple(places[first:last] if loop else _trimmed(places[first:last], edges.ends) for (first, last), loop in zip(pairwise(offsets.tolist()), closed.tolist(), strict=True))
    kept = tuple(index for index, run in enumerate(runs) if len(run))
    return _stated(numpy.concatenate([runs[index] for index in kept]), numpy.cumsum((0, *(len(runs[index]) for index in kept))), closed[list(kept)]) if kept else None


def _trimmed(run: NDArray[numpy.float64], ends: tuple[float, float], /) -> NDArray[numpy.float64]:
    """Takes a distance off both ends of a run of places. It starts at the end toward the lower X, Y or Z, by the axis it runs along most, so a changed mesh leaves its ends where they were."""
    way = run[-1, :3] - run[0, :3]
    ordered = run if way[numpy.argmax(numpy.abs(way))] >= 0.0 else run[::-1]
    along = numpy.r_[0.0, numpy.cumsum(numpy.linalg.vector_norm(numpy.diff(ordered[:, :3], axis=0), axis=1))]
    first, last = ends[0], along[-1] - ends[1]
    at = numpy.r_[first, along[(along > first) & (along < last)], last]
    return numpy.stack([numpy.interp(at, along, lane) for lane in ordered.T], axis=1) if first < last else run[:0]


def _placed(curves: GeometryComponent, frame: NDArray[numpy.float64], /) -> NDArray[numpy.float64]:
    """Moves the points of curves into a space."""
    points = numpy.asarray(curves.attributes["position"].values, numpy.float64)
    return (numpy.c_[points, numpy.ones(len(points))] @ frame.T)[:, :3]


def _column(curves: GeometryComponent, name: str, usual: float, count: int, /) -> NDArray[numpy.float64]:
    held = curves.attributes.get(name)
    return numpy.full(count, usual) if held is None or isinstance(held.values, tuple) else numpy.asarray(held.values, numpy.float64)


def _stated(rows: NDArray[numpy.float64], offsets: NDArray[numpy.integer], closed: NDArray[numpy.float64], /) -> tuple[Mapping[str, object], ...]:
    """States columns of places, half widths, normals and pressure as strokes, a closed one back to where it begins."""
    begins = numpy.iinfo(numpy.uint32).max
    order = [
        (index, position > first)
        for (first, last), cyclic in zip(pairwise(offsets.tolist()), closed.tolist(), strict=True)
        for position, index in enumerate((*range(first, last), *((first,) if cyclic and last - first > 2 else ())), first)
    ]
    return tuple(
        {
            "position": rows[index, :3].tolist(),
            "width": float(rows[index, 3]),
            "facing": rows[index, 4:7].tolist(),
            "pressure": float(rows[index, 7]),
            "from": row - 1 if joins else begins,
            "smoothness": 0.0,
        }
        for row, (index, joins) in enumerate(order)
    )


def _facing(receiver: Receiver, places: NDArray[numpy.float64], /) -> NDArray[numpy.float64]:
    """Outward normal of the face nearest to each place, up from a repeating plane, and none where the object has no faces."""
    if receiver.item is None:
        return numpy.broadcast_to((0.0, 0.0, 1.0), places.shape)
    graph = bpy.context.evaluated_depsgraph_get()
    item = receiver.item.evaluated_get(graph)
    if not isinstance(item.data, bpy.types.Mesh) or not len(item.data.polygons):
        return numpy.zeros_like(places)
    inverse = numpy.linalg.inv(numpy.array(item.matrix_world, numpy.float64))
    local = (numpy.c_[places, numpy.ones(len(places))] @ (inverse @ numpy.linalg.inv(receiver.frame)).T)[:, :3]
    normals = numpy.array([item.closest_point_on_mesh(point, depsgraph=graph)[2][:] for point in local.tolist()])
    turned = normals @ inverse[:3, :3] @ receiver.frame[:3, :3].T
    return turned / numpy.maximum(numpy.linalg.vector_norm(turned, axis=1, keepdims=True), numpy.finfo(numpy.float32).tiny)


def draw_strokes(rows: object, name: str, unit: float, scope: ExitStack, /) -> Outcome[bpy.types.Object]:
    """Builds a curve object from the places a design states, `unit` the meters of one length, with its width as radius."""
    held = msgspec.convert(rows, tuple[_Place, ...])
    starts = [index for index, place in enumerate(held) if place.before != index - 1]

    def filled(curve: bpy.types.Curve, /) -> Outcome[bpy.types.Object]:
        curve.dimensions = "3D"
        for first, last in pairwise((*starts, len(held))):
            root = (held[held[first].before],) if held[first].before < len(held) else ()
            path = (*root, *held[first:last])
            curved = any(place.smoothness > 0.0 for place in path)
            spline = curve.splines.new("BEZIER" if curved else "POLY")
            (spline.bezier_points if curved else spline.points).add(len(path) - 1)
            for bend, place in zip(spline.bezier_points, path):
                bend.co, bend.radius = tuple(lane / unit for lane in place.position), place.width / unit
                bend.handle_left_type = bend.handle_right_type = "AUTO" if place.smoothness > 0.0 else "VECTOR"
            for corner, place in zip(spline.points, path):
                corner.co, corner.radius = (*(lane / unit for lane in place.position), 1.0), place.width / unit
        return build_id(bpy_call(name, bpy.data.objects.new, label(name), curve), Ok, scope)

    return build_id(bpy_call(name, bpy.data.curves.new, label(name), "CURVE"), filled, scope) if held else Error(Fault.of(Reason.ABSENT, name, member="places along a stroke"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DrawnObject", "MarkedEdges"]
