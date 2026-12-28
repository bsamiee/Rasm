"""What stages read from the file: images, attributes painted on a mesh, and curves drawn over it."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import pairwise
from pathlib import Path
from typing import Annotated, Final, Self

import bpy
from expression import Error, Ok, option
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
from rasm.nodes.expressions.values import Expr
from rasm.nodes.geometry.evaluation import attach_modifier
from rasm.nodes.geometry.fields import transform_geometry
from rasm.nodes.groups.definitions import node_group
from rasm.records.faults import Fault, Outcome, present, Reason
from rasm.records.names import label
from rasm.textures.materials.listing import Plane

# --- [VALUES] ---------------------------------------------------------------------------

WAYPOINT: Final = "field_waypoint"
DRAWN: Final = (bpy.types.Curve, bpy.types.Curves, bpy.types.GreasePencil)

# --- [TYPES] ----------------------------------------------------------------------------


def read_plane(image: bpy.types.Image, /) -> Outcome[Plane]:
    """Reads the pixels an image shows, colors in linear Rec.709 and data as it is."""
    return read_image(image, PyOpenColorIO.GetCurrentConfig(), working="lin_rec709").map(lambda file: file.pixels)


class Receiver(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Object a design is formed over, a plane that repeats where nothing is stated.

    - `item`: The object, whose nearest face a drawn curve lies on
    - `frame`: Matrix from the world to the space the design is formed in, in meters
    - `unit`: Meters of one length of the scene
    - `painted`: Plane of what is painted on it under a name, `None` where nothing is
    - `pixels`: How an image is read whose pixels stand in no file
    - `strokes`: How the places along drawn curves are read, with whether they move with the material
    """

    item: bpy.types.Object | None = None
    frame: NDArray[numpy.float64] = msgspec.field(default_factory=lambda: numpy.eye(4))
    unit: float = 1.0
    painted: Callable[[str], Plane | None] = dict[str, Plane]().get
    pixels: Callable[[bpy.types.Image], Outcome[Plane]] = read_plane
    strokes: Callable[[bpy.types.Object, bool], Outcome[tuple[Mapping[str, object], ...]]] | None = None

    @classmethod
    def plane(cls) -> Self:
        """The plane that repeats, in the axes and units of the scene."""
        unit = length_scale(bpy.context.scene)
        return cls(frame=numpy.diag((unit, unit, unit, 1.0)), unit=unit)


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
    drawn, shape = Expr.of(bpy.types.GeometryNodeObjectInfo, source, socket="Geometry"), bpy.types.NodeSocketGeometry
    whole = transform_geometry(Expr.of(bpy.types.GeometryNodeRealizeInstances, drawn, socket_type=shape), drawn.at("Transform", bpy.types.NodeSocketMatrix))
    inked = Expr(kind=bpy.types.GeometryNodeGreasePencilToCurves, inputs=(("Grease Pencil", whole), ("Layers as Instances", False)), socket="Curves", socket_type=shape)
    return Expr(kind=bpy.types.GeometryNodeResampleCurve, inputs=(("Curve", Expr.of(bpy.types.GeometryNodeJoinGeometry, (whole, inked))), ("Mode", "Evaluated")), socket="Curve", socket_type=shape)


def read_strokes(source: bpy.types.Object, receiver: Receiver, namespace: str, /, *, relative: bool) -> Outcome[tuple[Mapping[str, object], ...]]:
    """States what is drawn on an object as places along strokes, in meters in the space a design is formed in.

    Curves, Bézier and NURBS paths and Grease Pencil are read as Blender evaluates them, modifiers
    included. Half the width is the radius, times the bevel depth of a curve that has one, and the
    pressure is the opacity. `relative` takes the coordinates as they are, for strokes that belong to
    the design and to no place in the world.

    Returns:
        One record per place, or a fault for an object that draws no curve.
    """
    with ExitStack() as scratch:
        scene = bpy.data.scenes.new(".strokes")
        scratch.callback(bpy.data.scenes.remove, scene)
        holder = bpy.data.objects.new(".strokes", bpy.data.pointclouds.new(".strokes"))
        scratch.callback(bpy.data.batch_remove, ids=(holder, holder.data))
        scene.collection.objects.link(holder)
        group = msgspec.structs.replace(_strokes.group, saved=Persistence.RUNTIME, single=False)
        return (
            attach_modifier(group, holder, namespace, {"source": source}, scope=scratch)
            .bind(lambda _: evaluated_depsgraph(scene.view_layers[0]))
            .bind(lambda graph: Geometry.of(holder, graph, attributes=("position", "radius", "opacity", "cyclic"), components=("CURVE",)))
            .bind(lambda held: present(source, "drawn curves", option.of_optional(held.components.get("CURVE")).filter(lambda drawn: "position" in drawn.attributes)))
            .map(partial(_waypoints, source, receiver, relative=relative))
        )


def _waypoints(source: bpy.types.Object, receiver: Receiver, curves: GeometryComponent, /, *, relative: bool) -> tuple[Mapping[str, object], ...]:
    world = numpy.array(source.matrix_world, numpy.float64)
    unit = float(numpy.cbrt(abs(numpy.linalg.det(receiver.frame[:3, :3]))))
    frame = numpy.diag((unit, unit, unit, 1.0)) @ numpy.linalg.inv(world) if relative else receiver.frame
    drawn = numpy.asarray(curves.attributes["position"].values, numpy.float64)
    points, offsets = numpy.c_[drawn, numpy.ones(len(drawn))], numpy.asarray(curves.offsets)
    places = (points @ frame.T)[:, :3]
    stretch = float(numpy.cbrt(abs(numpy.linalg.det((frame @ world)[:3, :3]))))
    depth = source.data.bevel_depth if isinstance(source.data, bpy.types.Curve) else 0.0

    def column(name: str, usual: float, count: int, /) -> NDArray[numpy.float64]:
        held = curves.attributes.get(name)
        return numpy.full(count, usual) if held is None or isinstance(held.values, tuple) else numpy.asarray(held.values, numpy.float64)

    width = column("radius", 1.0, len(places)) * (depth or 1.0) * stretch
    pressure = numpy.clip(column("opacity", 1.0, len(places)), 0.0, 1.0)
    closed = column("cyclic", 0.0, len(offsets) - 1)
    facing = _facing(receiver, places)
    begins = numpy.iinfo(numpy.uint32).max
    order = [
        (index, position > first)
        for (first, last), cyclic in zip(pairwise(offsets.tolist()), closed.tolist(), strict=True)
        for position, index in enumerate((*range(first, last), *((first,) if cyclic and last - first > 2 else ())), first)
    ]
    return tuple(
        {
            "position": places[index].tolist(),
            "width": float(width[index]),
            "facing": facing[index].tolist(),
            "pressure": float(pressure[index]),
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

__all__ = ()
