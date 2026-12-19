"""Geometry-node evaluation over point attributes."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial, reduce
from itertools import count, islice, starmap
from math import prod
from types import MappingProxyType
from typing import Final, Literal, overload, TYPE_CHECKING

import bpy
from expression import option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import ArrayLike, NDArray

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ..data.ids.evaluation import attribute_values, evaluated_depsgraph
from ..data.ids.ownership import Saved
from ..data.lifecycle.identity import Identity
from ..data.rna.paths import Struct, struct_at
from ..errors import HostReason
from .graph import RESULT
from .groups import built, modified
from .interface import Interface, Socket
from .sockets import base_socket
from .terms import Expr, group_input, Term

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] --------------------------------------------------------------------------------

type Samples = NDArray[numpy.float32 | numpy.int32 | numpy.bool_]

# --- [CONSTANTS] ----------------------------------------------------------------------------

STORED_ATTRIBUTES: Final[Mapping[type[bpy.types.NodeSocket], tuple["rna_enums.AttributeTypeItems", str, tuple[int, ...], type[numpy.float32 | numpy.int32 | numpy.bool_]]]] = MappingProxyType({
    bpy.types.NodeSocketFloat: ("FLOAT", "value", (), numpy.float32),
    bpy.types.NodeSocketInt: ("INT", "value", (), numpy.int32),
    bpy.types.NodeSocketBool: ("BOOLEAN", "value", (), numpy.bool_),
    bpy.types.NodeSocketVector: ("FLOAT_VECTOR", "vector", (3,), numpy.float32),
    bpy.types.NodeSocketRotation: ("QUATERNION", "value", (4,), numpy.float32),
    bpy.types.NodeSocketColor: ("FLOAT_COLOR", "color", (4,), numpy.float32),
    bpy.types.NodeSocketMatrix: ("FLOAT4X4", "value", (4, 4), numpy.float32),
})


COLUMN_SOCKETS: Final = {(shape, numpy.dtype(dtype).kind): socket for socket, (_, _, shape, dtype) in STORED_ATTRIBUTES.items()}


GEOMETRY_SOCKET: Final = Socket(key="geometry", kind=bpy.types.NodeSocketGeometry)

# --- [OPERATIONS] ---------------------------------------------------------------------------


def column(name: Term, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat) -> Expr:
    """Reads a named attribute as a native field in the receiving geometry context."""
    return Expr(
        kind=bpy.types.GeometryNodeInputNamedAttribute,
        inputs=(("Name", name),),
        members={"data_type": STORED_ATTRIBUTES[base_socket(socket_type)][0]},
        socket="Attribute",
        socket_type=socket_type,
        structure_type="FIELD",
    )


def at_index(value: Expr, domain: "rna_enums.AttributeDomainItems", index: Expr, /) -> Expr:
    """Evaluates a field at an element of the current geometry on the given domain."""
    return Expr(
        kind=bpy.types.GeometryNodeFieldAtIndex,
        inputs=(("Value", value), ("Index", index)),
        members={"domain": domain, "data_type": STORED_ATTRIBUTES[base_socket(value.socket_type)][0]},
        socket_type=value.socket_type,
    )


def stored(geometry: Term, name: Term, value: Expr, /, *, domain: "rna_enums.AttributeDomainItems" = "POINT", selection: Term = True) -> Expr:
    """Stores a field as a named attribute on the selected elements of a geometry domain."""
    selected = () if selection is True else (("Selection", selection),)
    return Expr(
        kind=bpy.types.GeometryNodeStoreNamedAttribute,
        inputs=(("Geometry", geometry), *selected, ("Name", name), ("Value", value)),
        members={"data_type": STORED_ATTRIBUTES[value.socket_type][0], "domain": domain},
        socket="Geometry",
        socket_type=bpy.types.NodeSocketGeometry,
    )


@overload
def sampled(
    identity: Identity, columns: Mapping[str, ArrayLike], *roots: Expr, native: Literal[False] = False, column_types: Mapping[str, type[bpy.types.NodeSocket]] = MappingProxyType({})
) -> Outcome[tuple[NDArray[numpy.float32], ...]]: ...


@overload
def sampled(
    identity: Identity, columns: Mapping[str, ArrayLike], *roots: Expr, native: bool, column_types: Mapping[str, type[bpy.types.NodeSocket]] = MappingProxyType({})
) -> Outcome[tuple[Samples, ...]]: ...


def sampled(
    identity: Identity, columns: Mapping[str, ArrayLike], *roots: Expr, native: bool = False, column_types: Mapping[str, type[bpy.types.NodeSocket]] = MappingProxyType({})
) -> Outcome[tuple[Samples, ...]]:
    """Evaluates point fields into arrays, with explicit column socket types and optional native result dtypes."""
    label = ".sampled"
    held = {name: numpy.asarray(values) for name, values in columns.items()}
    size = next((len(values) for values in held.values()), 0)
    names = (f"{label}_{index}" for index in count())
    outputs = tuple(zip(islice((name for name in names if name not in held), len(roots)), roots, strict=True))
    geometry = reduce(lambda geometry, pair: stored(geometry, *pair), outputs, group_input(GEOMETRY_SOCKET))

    def elements(attribute: bpy.types.Attribute, /) -> Outcome["bpy.types.bpy_prop_collection[Struct]"]:
        return struct_at(attribute, ("data",), bpy.types.bpy_prop_collection).to_result_with(partial(Fault.of, Reason.ABSENT, attribute, member="data"))

    def scratched(scratch: ExitStack) -> Outcome[tuple[Samples, ...]]:
        scene = bpy.data.scenes.new(label)
        scratch.callback(bpy.data.scenes.remove, scene)
        cloud = bpy.data.pointclouds.new(label)
        scratch.callback(bpy.data.pointclouds.remove, cloud)
        holder = bpy.data.objects.new(label, cloud)
        scratch.callback(bpy.data.objects.remove, holder, do_unlink=True)
        scene.collection.objects.link(holder)
        cloud.resize(size)
        attributes = cloud.attributes

        def attributed(name: str, values: "NDArray[numpy.generic[object]]") -> Outcome[None]:
            trailing = values.shape[1:]
            width = prod(trailing)
            family = "i" if values.dtype.kind == "u" else values.dtype.kind

            def inferred() -> type[bpy.types.NodeSocket]:
                scalar_or_vector = (width,) if width != 1 else ()
                return COLUMN_SOCKETS.get((trailing, family)) or COLUMN_SOCKETS.get((trailing, "f")) or COLUMN_SOCKETS.get((scalar_or_vector, family)) or COLUMN_SOCKETS[scalar_or_vector, "f"]

            socket = option.of_optional(column_types.get(name)).map(base_socket).default_with(inferred)
            kind, member, dimensions, dtype = STORED_ATTRIBUTES[socket]
            found = option.of_optional(attributes.get(name)).default_with(lambda: attributes.new(name, kind, "POINT"))
            plane = values.reshape((-1, *dimensions)).swapaxes(-1, -2) if len(dimensions) == 2 else values
            buffer = numpy.ascontiguousarray(plane, dtype=dtype).ravel()
            return elements(found).bind(lambda data: catch(data.foreach_set, exception=TypeError)(member, buffer).map_error(partial(Fault.of, HostReason.REFUSED, found)))

        def column_read(points: bpy.types.PointCloud, name: str, /) -> Outcome[Samples]:
            return (
                catch(lambda: points.attributes[name], exception=KeyError)()
                .map_error(partial(Fault.of, Reason.ABSENT, points.attributes, member=name))
                .bind(lambda attribute: catch(attribute_values, exception=TypeError)(attribute).map_error(partial(Fault.of, HostReason.REFUSED, points, member=name)))
                .map(lambda values: values if native else values.astype(numpy.float32, copy=False))
            )

        def geometry_read(_: bpy.types.NodesModifier, /) -> Outcome[tuple[Samples, ...]]:
            return (
                evaluated_depsgraph(scene.view_layers[0])
                .bind(lambda depsgraph: catch(holder.evaluated_get(depsgraph).evaluated_geometry, exception=TypeError)().map_error(partial(Fault.of, HostReason.REFUSED, holder)))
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
            accumulated(starmap(attributed, held.items()))
            .bind(lambda _: built(label, interface, {RESULT: geometry}, bpy.types.GeometryNodeTree, name=Some(label)))
            .bind(lambda group: modified(msgspec.structs.replace(group, saved=Saved.NEVER, single=False), holder, identity, scope=Some(scratch)))
            .bind(geometry_read)
        )

    with ExitStack() as scratch:
        return scratched(scratch)


# --- [COMPOSITION] --------------------------------------------------------------------------


POSITION: Final = column("position", bpy.types.NodeSocketVector)


W: Final = column("w")


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["POSITION", "W", "at_index", "column", "sampled", "stored"]
