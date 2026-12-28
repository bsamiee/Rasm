"""Geometry Nodes run on an object, as a modifier or a tool, and fields evaluated into arrays of points."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial, reduce
from itertools import count, islice, starmap
from math import prod
from types import MappingProxyType
from typing import Final, Literal, overload, TYPE_CHECKING

import bpy
from expression import Error, Ok, option
from expression.extra.result import catch
import msgspec.structs
import numpy
from numpy.typing import ArrayLike, NDArray

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.evaluation.depsgraph import evaluated_depsgraph
from rasm.datablocks.evaluation.geometry import member_values
from rasm.datablocks.ids.ownership import Persistence
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import struct_at
from rasm.datablocks.rna.values import Scalar, Value
from rasm.datablocks.rna.writes import write
from rasm.nodes.expressions.values import Expr
from rasm.nodes.geometry.attributes import STORED_ATTRIBUTES
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.groups.graphs import RESULT
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.interfaces.socket_types import base_socket
from rasm.nodes.interfaces.sockets import Socket
from rasm.nodes.settings.contents import EditorSettings
from rasm.nodes.trees.keys import KeyedTree
from rasm.records.faults import accumulated, Fault, Outcome, Reason, typed
from rasm.records.fields import Identifier
from rasm.records.transactions import commit

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


# --- [VALUES] ---------------------------------------------------------------------------

COLUMN_SOCKETS: Final = {(shape, numpy.dtype(dtype).kind): socket for socket, (_, _, shape, dtype) in STORED_ATTRIBUTES.items()}
GEOMETRY_SOCKET: Final = Socket(key="geometry", kind=bpy.types.NodeSocketGeometry)

# --- [TYPES] ----------------------------------------------------------------------------

type Samples = NDArray[numpy.float32 | numpy.int32 | numpy.bool_]

# --- [OPERATIONS] -----------------------------------------------------------------------


@overload
def evaluate_fields(
    namespace: str,
    columns: Mapping[str, ArrayLike],
    *roots: Expr,
    native: Literal[False] = False,
    column_types: Mapping[str, type[bpy.types.NodeSocket]] = MappingProxyType({}),
    size: int | None = None,
) -> Outcome[tuple[NDArray[numpy.float32], ...]]: ...


@overload
def evaluate_fields(
    namespace: str, columns: Mapping[str, ArrayLike], *roots: Expr, native: bool, column_types: Mapping[str, type[bpy.types.NodeSocket]] = MappingProxyType({}), size: int | None = None
) -> Outcome[tuple[Samples, ...]]: ...


def evaluate_fields(
    namespace: str, columns: Mapping[str, ArrayLike], *roots: Expr, native: bool = False, column_types: Mapping[str, type[bpy.types.NodeSocket]] = MappingProxyType({}), size: int | None = None
) -> Outcome[tuple[Samples, ...]]:
    """Evaluate point fields, broadcasting input columns across the inferred or supplied point count."""
    try:
        held = tuple((name, *_column(values, column_types.get(name))) for name, values in columns.items())
        extent = next(iter(numpy.broadcast_shapes(*(plane.shape[:1] for _, _, plane in held))), 0) if size is None else numpy.broadcast_shapes((size,))[0]
        buffers = tuple((name, kind, numpy.broadcast_to(plane, (extent, *plane.shape[1:])).ravel()) for name, kind, plane in held)
        if extent == 0:
            return Ok(tuple(numpy.empty((0, *dimensions), dtype=dtype if native else numpy.float32) for root in roots for _, _, dimensions, dtype in (STORED_ATTRIBUTES[root.socket_type],)))
    except (KeyError, TypeError, ValueError) as error:
        return Error(Fault.of(Reason.INVALID, columns.keys(), error))

    label = ".sampled"
    names = (name for index in count() if (name := f"{label}_{index}") not in columns)
    outputs = tuple(zip(islice(names, len(roots)), roots, strict=True))
    geometry = reduce(lambda held, pair: Expr.of(bpy.types.GeometryNodeStoreNamedAttribute, held, None, *pair), outputs, group_input(GEOMETRY_SOCKET))

    with ExitStack() as scratch:
        scene = bpy.data.scenes.new(label)
        scratch.callback(bpy.data.scenes.remove, scene)
        cloud = bpy.data.pointclouds.new(label)
        scratch.callback(bpy.data.pointclouds.remove, cloud)
        holder = bpy.data.objects.new(label, cloud)
        scratch.callback(bpy.data.objects.remove, holder, do_unlink=True)
        scene.collection.objects.link(holder)
        cloud.resize(extent)
        attributes = cloud.attributes

        def attributed(name: str, socket: type[bpy.types.NodeSocket], buffer: Samples, /) -> Outcome[None]:
            kind, member, _, _ = STORED_ATTRIBUTES[socket]
            found = option.of_optional(attributes.get(name)).default_with(lambda: attributes.new(name, kind, "POINT"))
            return (
                struct_at(found, "data", bpy.types.bpy_prop_collection)
                .to_result_with(partial(Fault.of, Reason.ABSENT, found, member="data"))
                .bind(lambda data: catch(data.foreach_set, exception=TypeError)(member, buffer).map_error(partial(Fault.of, BlenderReason.REFUSED, found)))
            )

        def column_read(points: bpy.types.PointCloud, name: str, /) -> Outcome[Samples]:
            return (
                catch(lambda: points.attributes[name], exception=KeyError)()
                .map_error(partial(Fault.of, Reason.ABSENT, points.attributes, member=name))
                .bind(lambda attribute: catch(lambda: member_values(attribute, "data"), exception=TypeError)().map_error(partial(Fault.of, BlenderReason.REFUSED, points, member=name)))
                .map(lambda values: values if native else values.astype(numpy.float32, copy=False))
            )

        def geometry_read(_: bpy.types.NodesModifier, /) -> Outcome[tuple[Samples, ...]]:
            return (
                evaluated_depsgraph(scene.view_layers[0])
                .bind(lambda depsgraph: catch(holder.evaluated_get(depsgraph).evaluated_geometry, exception=TypeError)().map_error(partial(Fault.of, BlenderReason.REFUSED, holder)))
                .bind(
                    lambda geometry: (
                        option
                        .of_optional(geometry.pointcloud)
                        .to_result_with(lambda: Fault.of(Reason.ABSENT, geometry, member="pointcloud"))
                        .bind(lambda points: accumulated(column_read(points, name) for name, _ in outputs))
                    )
                )
            )

        interface = Interface(inputs=(GEOMETRY_SOCKET,), outputs=(msgspec.structs.replace(GEOMETRY_SOCKET, key=RESULT),))
        return (
            accumulated(starmap(attributed, buffers))
            .bind(lambda _: NodeGroup.of(label, interface, {RESULT: geometry}, bpy.types.GeometryNodeTree, name=label))
            .bind(lambda group: attach_modifier(msgspec.structs.replace(group, saved=Persistence.RUNTIME, single=False), holder, namespace, scope=scratch))
            .bind(geometry_read)
        )


def _column(source: ArrayLike, declared: type[bpy.types.NodeSocket] | None, /) -> tuple[type[bpy.types.NodeSocket], Samples]:
    values = numpy.asarray(source)
    trailing = values.shape[1:]
    width = prod(trailing)
    flattened = (width,) if width != 1 else ()
    family = "i" if values.dtype.kind == "u" else values.dtype.kind
    choices = ((shape, kind) for shape in (trailing, flattened) for kind in (family, "f"))
    socket = base_socket(declared) if declared is not None else COLUMN_SOCKETS[next(filter(COLUMN_SOCKETS.__contains__, choices), (flattened, "f"))]
    _, _, dimensions, dtype = STORED_ATTRIBUTES[socket]
    length = 1 if values.ndim == 0 or values.shape == dimensions else values.shape[0]
    plane = values.astype(dtype, copy=False).reshape(length, *dimensions)
    return socket, plane.swapaxes(-1, -2) if len(dimensions) == 2 else plane


def attach_modifier(
    group: NodeGroup | bpy.types.GeometryNodeTree,
    owner: bpy.types.Object,
    namespace: str,
    inputs: Mapping[Identifier, Value | bpy.types.ID | EditorSettings] = MappingProxyType({}),
    /,
    *,
    name: str | None = None,
    scope: ExitStack | None = None,
) -> Outcome[bpy.types.NodesModifier]:
    """Attach a Geometry Nodes modifier with values by group input key."""

    def attached(resources: ExitStack, tree: bpy.types.GeometryNodeTree, /) -> Outcome[bpy.types.NodesModifier]:
        def bound(modifier: bpy.types.NodesModifier, /) -> Outcome[bpy.types.NodesModifier]:
            resources.callback(owner.modifiers.remove, modifier)
            return write(modifier, {"node_group": tree}).bind(lambda _: KeyedTree.of(tree, namespace).write(modifier, inputs, scope=resources)).map(lambda _: modifier)

        created = catch(owner.modifiers.new, exception=RuntimeError)(name or group.name, "NODES").map_error(partial(Fault.of, BlenderReason.REFUSED, owner))
        return created.bind(partial(typed, bpy.types.NodesModifier, owner)).bind(bound)

    def use(tree: bpy.types.NodeTree, resources: ExitStack, /) -> Outcome[bpy.types.NodesModifier]:
        return typed(bpy.types.GeometryNodeTree, group.name, tree).bind(partial(attached, resources))

    match group:
        case bpy.types.GeometryNodeTree():
            with ExitStack() as resources:
                return commit(use(group, resources), resources, scope)
        case _:
            return group.install(namespace, use=use, scope=scope)


def run_node_tool(
    tree: bpy.types.GeometryNodeTree, namespace: str, inputs: Mapping[Identifier, Scalar | tuple[Scalar, ...] | bpy.types.ID], /, *, override: bpy.types.ContextTempOverride | None = None
) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
    """Executes a native Geometry Nodes tool using its declared or native input identifiers."""
    identifier = tree.node_tool_idname
    register = catch(bpy.types.WindowManager.register_node_group_operators, exception=RuntimeError)
    return (
        KeyedTree
        .of(tree, namespace)
        .inputs(inputs)
        .bind(
            lambda values: (
                register()
                .map_error(partial(Fault.of, BlenderReason.REFUSED, tree, member=identifier))
                .bind(lambda _: call_operator(identifier, {"inputs": {key: {"value": value.name if isinstance(value, bpy.types.ID) else value} for key, value in values}}, override=override))
            )
        )
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["attach_modifier", "evaluate_fields", "run_node_tool"]
