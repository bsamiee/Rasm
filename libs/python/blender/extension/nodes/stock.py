"""Stock node inputs resolved from Blender's socket declarations."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack, nullcontext
from itertools import chain, count, groupby, takewhile
from types import MappingProxyType
from typing import Final

import bpy
from expression import Error, option
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ..data.lifecycle.registration import Resource
from ..data.rna.descriptors import Descriptor, Value
from ..data.rna.paths import rna_definition, subclass
from .sockets import DATA_TYPES, interface_of, new_group, socket_at

# --- [CONSTANTS] ----------------------------------------------------------------------------

SOCKET_BY_TEMPLATE: Final[Mapping[str, type[bpy.types.NodeSocket]]] = MappingProxyType({"VALUE": bpy.types.NodeSocketFloat, **{kind: socket for socket, kind in DATA_TYPES.items()}})


TREES: Final[Mapping[type[bpy.types.Node], type[bpy.types.NodeTree]]] = MappingProxyType({
    bpy.types.CompositorNode: bpy.types.CompositorNodeTree,
    bpy.types.GeometryNode: bpy.types.GeometryNodeTree,
    bpy.types.FunctionNode: bpy.types.GeometryNodeTree,
    bpy.types.ShaderNode: bpy.types.ShaderNodeTree,
    bpy.types.TextureNode: bpy.types.TextureNodeTree,
})

# --- [MODELS] -------------------------------------------------------------------------------


class StockInput(msgspec.Struct, frozen=True, kw_only=True):
    """Input of a stock node class by identifier, whose host declaration a socket takes in place of a stated class."""

    node: type[bpy.types.Node]
    input: str


class StockSpec(msgspec.Struct, frozen=True, kw_only=True):
    """Host declaration of a stock node input, independent of Blender data blocks."""

    kind: type[bpy.types.NodeSocket]
    description: str = ""
    min_value: float | None = None
    max_value: float | None = None
    default_value: Value = None


STOCK_INPUTS: Final = Resource[dict[StockInput, StockSpec]](made=lambda _: nullcontext({}))

# --- [OPERATIONS] ---------------------------------------------------------------------------


def resolve_stocks(requests: Iterable[StockInput], /, *, stocks: dict[StockInput, StockSpec] | None = None) -> Outcome[Mapping[StockInput, StockSpec]]:
    """Resolves missing declarations with one scratch group per tree kind and one node per class."""
    held = {} if stocks is None else stocks
    pending = tuple(stock for stock in dict.fromkeys(requests) if stock not in held)

    def tree_for(stock: StockInput) -> Outcome[tuple[type[bpy.types.NodeTree], StockInput]]:
        return (
            option
            .of_optional(next((tree for base, tree in TREES.items() if issubclass(stock.node, base)), None))
            .map(lambda tree: (tree, stock))
            .to_result_with(lambda: Fault.of(Reason.ABSENT, stock.node, member="node tree kind"))
        )

    def grouped(pairs: tuple[tuple[type[bpy.types.NodeTree], StockInput], ...]) -> Outcome[Mapping[StockInput, StockSpec]]:
        ordered = sorted(pairs, key=lambda pair: pair[0].__name__)
        batches = (stock_group(tree, tuple(stock for _, stock in members)) for tree, members in groupby(ordered, key=lambda pair: pair[0]))

        def stored(rows: tuple[tuple[tuple[StockInput, StockSpec], ...], ...]) -> Mapping[StockInput, StockSpec]:
            held.update(chain.from_iterable(rows))
            return held

        return accumulated(batches).map(stored)

    return accumulated(map(tree_for, pending)).bind(grouped)


def stock_group(tree_kind: type[bpy.types.NodeTree], batch: tuple[StockInput, ...], /) -> Outcome[tuple[tuple[StockInput, StockSpec], ...]]:
    """Reads stock declarations via native links to Group Input's virtual socket."""
    with ExitStack() as scratch:

        def inspect_batch(tree: bpy.types.NodeTree) -> Outcome[tuple[tuple[StockInput, StockSpec], ...]]:
            scratch.callback(bpy.data.node_groups.remove, tree)
            entered = tree.nodes.new(rna_definition(bpy.types.NodeGroupInput).identifier)
            nodes = {kind: tree.nodes.new(rna_definition(kind).identifier) for kind in dict.fromkeys(stock.node for stock in batch)}

            def read(stock: StockInput) -> Outcome[tuple[StockInput, StockSpec]]:
                def linked(target: bpy.types.NodeSocket) -> Outcome[tuple[StockInput, StockSpec]]:
                    linked = tree.links.new(entered.outputs[-1], target, handle_dynamic_sockets=True)
                    match linked:
                        case bpy.types.NodeLink(from_socket=bpy.types.NodeSocket(identifier=identifier)):
                            return (
                                option
                                .of_optional(next((item for item in interface_of(tree).items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocket) and item.identifier == identifier), None))
                                .to_result_with(lambda: Fault.of(Reason.ABSENT, stock.node, member=stock.input))
                                .bind(lambda item: subclass(bpy.types.NodeSocket, item.bl_socket_idname).map(lambda kind: (stock, read_spec(item, kind))))
                            )
                        case _:
                            return Error(Fault.of(Reason.ABSENT, stock.node, member=stock.input))

                return socket_at(nodes[stock.node].inputs, stock.input).bind(linked)

            return accumulated(map(read, batch))

        return new_group(tree_kind, ".stock").bind(inspect_batch)


def read_spec(item: bpy.types.NodeTreeInterfaceSocket, kind: type[bpy.types.NodeSocket], /) -> StockSpec:
    """Reads transferable host properties from a native interface socket."""

    def read(name: str) -> Value:
        return Descriptor.resolve(item, (name,), bpy.types.Property).map(lambda descriptor: descriptor.read(item)).default_value(None)

    low, high = read("min_value"), read("max_value")
    return StockSpec(
        kind=kind, description=item.description, min_value=low if isinstance(low, int | float) else None, max_value=high if isinstance(high, int | float) else None, default_value=read("default_value")
    )


def template_kind(stock: StockInput, /) -> type[bpy.types.NodeSocket]:
    """Reads stock socket type from Blender's static input template without modifying the host."""
    template = getattr(stock.node, "input_template", None)
    templates = takewhile(lambda item: item is not None, map(template, count())) if callable(template) else ()
    return next(
        (SOCKET_BY_TEMPLATE.get(item.type, bpy.types.NodeSocketFloat) for item in templates if isinstance(item, bpy.types.NodeInternalSocketTemplate) and stock.input in {item.identifier, item.name}),
        bpy.types.NodeSocketFloat,
    )


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["STOCK_INPUTS", "StockInput", "StockSpec", "resolve_stocks", "template_kind"]
