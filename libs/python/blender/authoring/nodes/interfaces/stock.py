"""Stock node inputs resolved from Blender's socket declarations."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import cache, partial
from itertools import count, takewhile
from types import MappingProxyType
from typing import Final

import bpy
from expression import Error, Ok, option
from expression.extra.result import catch
import msgspec

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import bpy_type
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import assigned
from rasm.nodes.interfaces.sockets import DATA_TYPES, interface_sockets, socket_at
from rasm.nodes.trees.editing import created, new_group
from rasm.nodes.trees.writes import writable_members
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason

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
    read = catch(stock_spec, exception=LookupError)
    return accumulated(read(stock).map(lambda spec: (stock, spec)).map_error(partial(Fault.of, BlenderReason.REFUSED, stock.node, member=stock.input)) for stock in dict.fromkeys(requests)).map(
        dict[StockInput, StockSpec]
    )


@cache
def stock_spec(stock: StockInput, /) -> StockSpec:
    """Reads the interface socket Blender makes for a link into the input, in a scratch group removed at once, raising `LookupError` when refused so a later call reads again."""
    kind = next((tree for base, tree in TREES.items() if issubclass(stock.node, base)), bpy.types.GeometryNodeTree)

    def linked(tree: bpy.types.NodeTree, inlet: bpy.types.NodeGroupInput, target: bpy.types.NodeSocket, /) -> Outcome[bpy.types.NodeTreeInterfaceSocket]:
        return (
            catch(tree.links.new, exception=RuntimeError)(inlet.outputs[-1], target, handle_dynamic_sockets=True)
            .map_error(partial(Fault.of, BlenderReason.REFUSED, stock.node))
            .bind(lambda _: option.of_optional(next(interface_sockets(tree), None)).to_result_with(partial(Fault.of, Reason.ABSENT, stock.node, member=stock.input)))
        )

    def described(socket: bpy.types.NodeTreeInterfaceSocket, /) -> Outcome[StockSpec]:
        held = writable_members(socket)
        low, high = (bound if isinstance(bound := held.get((name,)), int | float) else None for name in ("min_value", "max_value"))
        return bpy_type(bpy.types.NodeSocket, socket.bl_socket_idname).map(
            lambda kind: StockSpec(kind=kind, description=socket.description, min_value=low, max_value=high, default_value=held.get(("default_value",)))
        )

    with ExitStack() as scratch:

        def read(tree: bpy.types.NodeTree, /) -> Outcome[StockSpec]:
            scratch.callback(bpy.data.node_groups.remove, tree, do_unlink=False)
            target = created(tree, stock.node).bind(lambda node: assigned(node, dict(stock.members)).bind(lambda _: socket_at(node.inputs, stock.input)))
            return combined(created(tree, bpy.types.NodeGroupInput), target).bind(partial(linked, tree)).bind(described)

        match new_group(kind, ".stock").bind(read):
            case Ok(spec):
                return spec
            case Error(faults):
                raise LookupError("\n".join(fault.message for fault in faults))


def template_kind(stock: StockInput, /) -> type[bpy.types.NodeSocket]:
    """Reads a static declaration when available, otherwise resolves the configured native socket."""
    return (None if stock.members else static_kind(stock.node, stock.input, output=False)) or stock_spec(stock).kind


@cache
def static_kind(node: type[bpy.types.Node], address: str | int, /, *, output: bool) -> type[bpy.types.NodeSocket] | None:
    """Reads a static socket template by position, identifier or name when the native node exposes one."""
    template: Callable[[int], bpy.types.NodeInternalSocketTemplate | None] = getattr(node, "output_template" if output else "input_template", lambda _: None)
    held = tuple(item for item in takewhile(lambda item: item is not None, map(template, count())) if item is not None)
    named = {item.name: item for item in reversed(held)} | {item.identifier: item for item in reversed(held)}
    found = next(iter(held[address : address + 1]), None) if isinstance(address, int) else named.get(address)
    return None if found is None else SOCKET_BY_TEMPLATE.get(found.type)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["StockInput", "StockSpec", "resolve_stocks"]
