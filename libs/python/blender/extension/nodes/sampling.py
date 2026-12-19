"""Geometry-node evaluation over point attributes."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial, reduce
from itertools import starmap
from types import MappingProxyType
from typing import Final, TYPE_CHECKING

import bpy
from expression import Error, option, Some, try_downcast
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import ArrayLike, NDArray

from rasm.records.faults import accumulated, Fault, Outcome, paired, Reason, typed

from ..data.ids.evaluation import evaluated_depsgraph
from ..data.ids.ownership import tracked
from ..data.lifecycle.identity import Identity
from ..data.rna.descriptors import written
from ..errors import HostReason
from .graph import RESULT
from .groups import built
from .interface import Interface, Socket
from .reconcile import reconciled
from .sockets import new_group
from .terms import Expr, group_input

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [CONSTANTS] ----------------------------------------------------------------------------

PointAttribute = bpy.types.FloatAttribute | bpy.types.IntAttribute | bpy.types.BoolAttribute | bpy.types.FloatVectorAttribute | bpy.types.FloatColorAttribute


STORED_ATTRIBUTES: Final[Mapping[type[bpy.types.NodeSocket], tuple["rna_enums.AttributeTypeItems", str, int]]] = MappingProxyType({
    bpy.types.NodeSocketFloat: ("FLOAT", "value", 1),
    bpy.types.NodeSocketInt: ("INT", "value", 1),
    bpy.types.NodeSocketBool: ("BOOLEAN", "value", 1),
    bpy.types.NodeSocketVector: ("FLOAT_VECTOR", "vector", 3),
    bpy.types.NodeSocketColor: ("FLOAT_COLOR", "color", 4),
})


COLUMN_SOCKETS: Final[Mapping[int, type[bpy.types.NodeSocket]]] = MappingProxyType({1: bpy.types.NodeSocketFloat, 3: bpy.types.NodeSocketVector, 4: bpy.types.NodeSocketColor})


GEOMETRY_SOCKET: Final = Socket(key="geometry", kind=bpy.types.NodeSocketGeometry)

# --- [OPERATIONS] ---------------------------------------------------------------------------


def column(name: str, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat) -> Expr:
    """Reads one named per-point column `sampled` writes, as `socket_type`."""
    return Expr(kind=bpy.types.GeometryNodeInputNamedAttribute, inputs=(("Name", name),), members={"data_type": STORED_ATTRIBUTES[socket_type][0]}, socket="Attribute", socket_type=socket_type)


def sampled(identity: Identity, columns: Mapping[str, ArrayLike], *roots: Expr) -> Outcome[tuple[NDArray[numpy.float32], ...]]:
    """Evaluates expressions over named per-point columns through stock geometry nodes over a scratch point cloud."""
    label = ".sampled"
    held = {name: numpy.ascontiguousarray(values, dtype=numpy.float32) for name, values in columns.items()}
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

    def scratched(scratch: ExitStack) -> Outcome[tuple[NDArray[numpy.float32], ...]]:
        scene = bpy.data.scenes.new(label)
        cloud = bpy.data.pointclouds.new(label)
        holder = bpy.data.objects.new(label, cloud)
        scratch.callback(bpy.data.batch_remove, ids=(holder, cloud, scene))
        scene.collection.objects.link(holder)
        cloud.resize(count)
        attributes = cloud.attributes

        def attributed(name: str, values: NDArray[numpy.float32]) -> Outcome[None]:
            kind, member, _ = STORED_ATTRIBUTES[COLUMN_SOCKETS[1 if values.ndim == 1 else values.shape[1]]]
            found = option.of_optional(attributes.get(name)).default_with(lambda: attributes.new(name, kind, "POINT"))
            return (
                catch(found.data.foreach_set, exception=TypeError)(member, values.ravel()).map_error(partial(Fault.of, HostReason.REFUSED, found))
                if isinstance(found, PointAttribute)
                else Error(Fault.of(HostReason.REFUSED, found, found.data_type))
            )

        def column_read(points: bpy.types.PointCloud, name: str, socket_type: type[bpy.types.NodeSocket]) -> Outcome[NDArray[numpy.float32]]:
            _, member, width = STORED_ATTRIBUTES[socket_type]
            values = numpy.empty(count * width, dtype=numpy.float32)

            def read(attribute: PointAttribute) -> Outcome[NDArray[numpy.float32]]:
                return (
                    catch(attribute.data.foreach_get, exception=TypeError)(member, values)
                    .map_error(partial(Fault.of, HostReason.REFUSED, attribute))
                    .map(lambda _: values if width == 1 else values.reshape(count, width))
                )

            return (
                catch(lambda: points.attributes[name], exception=KeyError)()
                .map_error(partial(Fault.of, Reason.ABSENT, points.attributes, member=name))
                .bind(lambda found: read(found) if isinstance(found, PointAttribute) else Error(Fault.of(HostReason.REFUSED, found, found.data_type)))
            )

        def geometry_read(tree: bpy.types.NodeTree) -> Outcome[tuple[NDArray[numpy.float32], ...]]:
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
            .bind(
                lambda _: paired(
                    built(label, interface, {RESULT: stored}, bpy.types.GeometryNodeTree, name=Some(label)), tracked(scratch, bpy.data.node_groups.remove, new_group(bpy.types.GeometryNodeTree, label))
                )
            )
            .bind(lambda pair: reconciled(*pair, identity).map(lambda _: pair[1]))
            .bind(geometry_read)
        )

    with ExitStack() as scratch:
        return scratched(scratch)


# --- [COMPOSITION] --------------------------------------------------------------------------


POSITION: Final = column("position", bpy.types.NodeSocketVector)


W: Final = column("w")


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["POSITION", "W", "column", "sampled"]
