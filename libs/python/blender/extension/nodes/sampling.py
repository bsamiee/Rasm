"""Geometry-node evaluation over point attributes."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial, reduce
from itertools import starmap
from types import MappingProxyType
from typing import Final, Literal, overload, TYPE_CHECKING, TypeIs

import bpy
from expression import Error, option, Some, try_downcast
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import ArrayLike, NDArray

from rasm.records.faults import accumulated, Fault, Outcome, Reason, typed

from ..data.ids.evaluation import evaluated_depsgraph
from ..data.ids.ownership import Saved
from ..data.lifecycle.identity import Identity
from ..data.rna.descriptors import written
from ..errors import HostReason
from .graph import RESULT
from .groups import built
from .interface import Interface, Socket
from .reconcile import made
from .terms import Expr, group_input

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] --------------------------------------------------------------------------------

type Samples = NDArray[numpy.float32 | numpy.int32 | numpy.bool_]
type PointAttribute = bpy.types.FloatAttribute | bpy.types.IntAttribute | bpy.types.BoolAttribute | bpy.types.FloatVectorAttribute | bpy.types.FloatColorAttribute

# --- [CONSTANTS] ----------------------------------------------------------------------------

STORED_ATTRIBUTES: Final[Mapping[type[bpy.types.NodeSocket], tuple["rna_enums.AttributeTypeItems", str, int, type[numpy.float32 | numpy.int32 | numpy.bool_]]]] = MappingProxyType({
    bpy.types.NodeSocketFloat: ("FLOAT", "value", 1, numpy.float32),
    bpy.types.NodeSocketInt: ("INT", "value", 1, numpy.int32),
    bpy.types.NodeSocketBool: ("BOOLEAN", "value", 1, numpy.bool_),
    bpy.types.NodeSocketVector: ("FLOAT_VECTOR", "vector", 3, numpy.float32),
    bpy.types.NodeSocketColor: ("FLOAT_COLOR", "color", 4, numpy.float32),
})


COLUMN_SOCKETS: Final = {(width, numpy.dtype(dtype).kind): socket for socket, (_, _, width, dtype) in STORED_ATTRIBUTES.items()}


GEOMETRY_SOCKET: Final = Socket(key="geometry", kind=bpy.types.NodeSocketGeometry)

# --- [OPERATIONS] ---------------------------------------------------------------------------


def column(name: str, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat) -> Expr:
    """Reads one named per-point column `sampled` writes, as `socket_type`."""
    return Expr(kind=bpy.types.GeometryNodeInputNamedAttribute, inputs=(("Name", name),), members={"data_type": STORED_ATTRIBUTES[socket_type][0]}, socket="Attribute", socket_type=socket_type)


def _point_attribute(attribute: bpy.types.Attribute, /) -> TypeIs[PointAttribute]:
    return isinstance(attribute, bpy.types.FloatAttribute | bpy.types.IntAttribute | bpy.types.BoolAttribute | bpy.types.FloatVectorAttribute | bpy.types.FloatColorAttribute)


@overload
def sampled(identity: Identity, columns: Mapping[str, ArrayLike], *roots: Expr, native: Literal[False] = False) -> Outcome[tuple[NDArray[numpy.float32], ...]]: ...


@overload
def sampled(identity: Identity, columns: Mapping[str, ArrayLike], *roots: Expr, native: bool) -> Outcome[tuple[Samples, ...]]: ...


def sampled(identity: Identity, columns: Mapping[str, ArrayLike], *roots: Expr, native: bool = False) -> Outcome[tuple[Samples, ...]]:
    """Evaluates per-point expressions, with optional native float32, int32, and boolean results."""
    label = ".sampled"
    held = {name: numpy.asarray(values) for name, values in columns.items()}
    count = len(next(iter(held.values()), numpy.zeros(0)))
    names = tuple(f"{label}_{index}" for index in range(len(roots)))
    stored = reduce(
        lambda geometry, pair: Expr(
            kind=bpy.types.GeometryNodeStoreNamedAttribute,
            inputs=(("Geometry", geometry), ("Name", pair[0]), ("Value", pair[1])),
            members={"data_type": STORED_ATTRIBUTES[pair[1].socket_type][0], "domain": "POINT"},
            socket="Geometry",
            socket_type=bpy.types.NodeSocketGeometry,
        ),
        zip(names, roots),
        group_input(GEOMETRY_SOCKET.key, bpy.types.NodeSocketGeometry),
    )

    def scratched(scratch: ExitStack) -> Outcome[tuple[Samples, ...]]:
        scene = bpy.data.scenes.new(label)
        scratch.callback(bpy.data.scenes.remove, scene)
        cloud = bpy.data.pointclouds.new(label)
        scratch.callback(bpy.data.pointclouds.remove, cloud)
        holder = bpy.data.objects.new(label, cloud)
        scratch.callback(bpy.data.objects.remove, holder, do_unlink=True)
        scene.collection.objects.link(holder)
        cloud.resize(count)
        attributes = cloud.attributes

        def attributed(name: str, values: "NDArray[numpy.generic[object]]") -> Outcome[None]:
            width = 1 if values.ndim == 1 else values.shape[1]
            family = "i" if values.dtype.kind == "u" else values.dtype.kind
            socket = COLUMN_SOCKETS.get((width, family), COLUMN_SOCKETS[width, "f"])
            kind, member, _, dtype = STORED_ATTRIBUTES[socket]
            found = option.of_optional(attributes.get(name)).default_with(lambda: attributes.new(name, kind, "POINT"))
            return (
                catch(found.data.foreach_set, exception=TypeError)(member, numpy.ascontiguousarray(values, dtype=dtype).ravel()).map_error(partial(Fault.of, HostReason.REFUSED, found))
                if _point_attribute(found)
                else Error(Fault.of(HostReason.REFUSED, found, found.data_type))
            )

        def column_read(points: bpy.types.PointCloud, name: str, socket_type: type[bpy.types.NodeSocket]) -> Outcome[Samples]:
            _, member, width, dtype = STORED_ATTRIBUTES[socket_type]
            values = numpy.empty((count,) if width == 1 else (count, width), dtype=dtype)

            def read(attribute: PointAttribute) -> Outcome[Samples]:
                return (
                    catch(attribute.data.foreach_get, exception=TypeError)(member, values.ravel())
                    .map_error(partial(Fault.of, HostReason.REFUSED, attribute))
                    .map(lambda _: values if native else values.astype(numpy.float32, copy=False))
                )

            return (
                catch(lambda: points.attributes[name], exception=KeyError)()
                .map_error(partial(Fault.of, Reason.ABSENT, points.attributes, member=name))
                .bind(lambda found: read(found) if _point_attribute(found) else Error(Fault.of(HostReason.REFUSED, found, found.data_type)))
            )

        def geometry_read(tree: bpy.types.NodeTree) -> Outcome[tuple[Samples, ...]]:
            return (
                typed(bpy.types.NodesModifier, holder.modifiers, holder.modifiers.new("Field", "NODES"))
                .bind(lambda modifier: written(modifier, ("node_group",), tree))
                .bind(lambda _: evaluated_depsgraph(scene.view_layers[0]))
                .bind(lambda depsgraph: catch(holder.evaluated_get(depsgraph).evaluated_geometry, exception=TypeError)().map_error(partial(Fault.of, HostReason.REFUSED, holder)))
                .bind(
                    lambda geometry: (
                        option
                        .of_optional(try_downcast(bpy.types.PointCloud, geometry.pointcloud))
                        .to_result_with(lambda: Fault.of(Reason.ABSENT, geometry, member="pointcloud"))
                        .bind(lambda points: accumulated(column_read(points, name, root.socket_type) for name, root in zip(names, roots)))
                    )
                )
            )

        interface = Interface(inputs=(GEOMETRY_SOCKET,), outputs=(msgspec.structs.replace(GEOMETRY_SOCKET, key=RESULT),))
        return (
            accumulated(starmap(attributed, held.items()))
            .bind(lambda _: built(label, interface, {RESULT: stored}, bpy.types.GeometryNodeTree, name=Some(label)))
            .bind(lambda group: made(msgspec.structs.replace(group, saved=Saved.NEVER, single=False), identity, scope=Some(scratch)))
            .bind(geometry_read)
        )

    with ExitStack() as scratch:
        return scratched(scratch)


# --- [COMPOSITION] --------------------------------------------------------------------------


POSITION: Final = column("position", bpy.types.NodeSocketVector)


W: Final = column("w")


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["POSITION", "W", "column", "sampled"]
