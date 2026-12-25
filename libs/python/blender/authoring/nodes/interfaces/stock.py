"""Stock node inputs resolved from Blender's socket declarations."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import cache, partial
from itertools import count, takewhile
from types import MappingProxyType
from typing import Final

import bpy
from expression import option
from expression.extra.result import catch
import msgspec

from rasm.datablocks.errors import HostReason
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.edits import assigned
from rasm.datablocks.rna.paths import RnaPath, subclass
from rasm.datablocks.rna.values import Value
from rasm.nodes.interfaces.sockets import DATA_TYPES, interface_sockets, socket_at
from rasm.nodes.trees.editing import created, new_group
from rasm.records.faults import accumulated, Fault, Faults, joined, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

SOCKET_BY_TEMPLATE: Final[Mapping[str, type[bpy.types.NodeSocket]]] = MappingProxyType({"VALUE": bpy.types.NodeSocketFloat, **{kind: socket for socket, kind in DATA_TYPES.items()}})

TREES: Final[Mapping[type[bpy.types.Node], type[bpy.types.NodeTree]]] = MappingProxyType({
    bpy.types.CompositorNode: bpy.types.CompositorNodeTree,
    bpy.types.GeometryNode: bpy.types.GeometryNodeTree,
    bpy.types.FunctionNode: bpy.types.GeometryNodeTree,
    bpy.types.ShaderNode: bpy.types.ShaderNodeTree,
    bpy.types.TextureNode: bpy.types.TextureNodeTree,
})

# --- [TYPES] ----------------------------------------------------------------------------


class StockInput(msgspec.Struct, frozen=True, kw_only=True):
    """Input of a stock node class by identifier, whose host declaration a socket takes in place of a stated class."""

    node: type[bpy.types.Node]
    input: str | int
    members: tuple[tuple[RnaPath, Value], ...] = ()


class StockSpec(msgspec.Struct, frozen=True, kw_only=True):
    """Host declaration of a stock node input, independent of Blender data blocks."""

    kind: type[bpy.types.NodeSocket]
    description: str = ""
    min_value: float | None = None
    max_value: float | None = None
    default_value: Value = None


# --- [OPERATIONS] -----------------------------------------------------------------------


def resolve_stocks(requests: Iterable[StockInput], /) -> Outcome[Mapping[StockInput, StockSpec]]:
    """Resolves every distinct declaration, each read from Blender once per process."""
    return accumulated(stock_spec(stock).map(lambda spec: (stock, spec)) for stock in dict.fromkeys(requests)).map(dict)


@cache
def stock_spec(stock: StockInput, /) -> Outcome[StockSpec]:
    """Reads a declaration from the interface socket Blender makes for a link into the input, in a scratch group removed at once."""
    absent = partial(Fault.of, Reason.ABSENT, stock.node)

    def declared(tree: bpy.types.NodeTree, link: bpy.types.NodeLink | None, /) -> Outcome[StockSpec]:
        source = None if link is None else link.from_socket
        held = next((item for item in interface_sockets(tree) if source is not None and item.identifier == source.identifier), None)
        return (
            option
            .of_optional(held)
            .to_result_with(lambda: absent(member=stock.input))
            .bind(lambda socket: subclass(bpy.types.NodeSocket, socket.bl_socket_idname).map(lambda kind: read_spec(socket, kind)))
        )

    def linked(tree: bpy.types.NodeTree, inlet: bpy.types.NodeGroupInput, target: bpy.types.NodeSocket, /) -> Outcome[StockSpec]:
        return (
            catch(tree.links.new, exception=RuntimeError)(inlet.outputs[-1], target, handle_dynamic_sockets=True)
            .map_error(partial(Fault.of, HostReason.REFUSED, stock.node, member=stock.input))
            .bind(partial(declared, tree))
        )

    with ExitStack() as scratch:

        def read(tree: bpy.types.NodeTree, /) -> Outcome[StockSpec]:
            scratch.callback(bpy.data.node_groups.remove, tree, do_unlink=False)
            target = created(tree, stock.node).bind(lambda node: assigned(node, dict(stock.members)).bind(lambda _: socket_at(node.inputs, stock.input)))
            return joined(partial(linked, tree), created(tree, bpy.types.NodeGroupInput), target)

        return (
            option
            .of_optional(next((tree for base, tree in TREES.items() if issubclass(stock.node, base)), None))
            .to_result_with(lambda: absent(member="node tree kind"))
            .bind(lambda kind: new_group(kind, ".stock"))
            .bind(read)
        )


def read_spec(item: bpy.types.NodeTreeInterfaceSocket, kind: type[bpy.types.NodeSocket], /) -> StockSpec:
    """Reads transferable host properties from a native interface socket."""

    def read(name: str) -> Value:
        return Descriptor.resolve(item, (name,), bpy.types.Property).map(lambda descriptor: descriptor.read(item)).default_value(None)

    low, high = (bound if isinstance(bound, int | float) else None for bound in map(read, ("min_value", "max_value")))
    return StockSpec(kind=kind, description=item.description, min_value=low, max_value=high, default_value=read("default_value"))


def template_kind(stock: StockInput, /) -> type[bpy.types.NodeSocket]:
    """Reads a static declaration when available, otherwise resolves the configured native socket."""

    def refused(faults: Faults) -> type[bpy.types.NodeSocket]:
        raise LookupError(stock, faults)

    return (None if stock.members else static_kind(stock.node, stock.input, output=False)) or stock_spec(stock).map(lambda spec: spec.kind).default_with(refused)


@cache
def static_kind(node: type[bpy.types.Node], address: str | int, /, *, output: bool) -> type[bpy.types.NodeSocket] | None:
    """Reads a static socket template by position, identifier or name when the native node exposes one."""
    template: Callable[[int], bpy.types.NodeInternalSocketTemplate | None] = getattr(node, "output_template" if output else "input_template", lambda _: None)
    if isinstance(address, int):
        found = template(address)
    else:
        templates = tuple(item for item in takewhile(lambda item: item is not None, map(template, count())) if item is not None and item.type in SOCKET_BY_TEMPLATE)
        found = next((item for item in templates if item.identifier == address), None) or next((item for item in templates if item.name == address), None)
    return None if found is None else SOCKET_BY_TEMPLATE.get(found.type)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["StockInput", "StockSpec", "resolve_stocks"]
