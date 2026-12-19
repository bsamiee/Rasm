"""Stock node inputs resolved from Blender's socket declarations."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack, nullcontext
from functools import cache, partial
from itertools import chain, count, groupby, starmap, takewhile
from types import MappingProxyType
from typing import Final

import bpy
from expression import Error, Ok, option
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason

from ..data.lifecycle.registration import Resource
from ..data.rna.descriptors import Descriptor, Value
from ..data.rna.paths import RnaPath, subclass
from ..data.rna.snapshots import assigned
from ..errors import HostReason
from .sockets import DATA_TYPES, interface_of, new_group, socket_at
from .trees import created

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
    members: tuple[tuple[RnaPath, Value], ...] = ()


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
    """Resolves missing declarations with one scratch group per tree kind and one node per configuration."""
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
            interface = interface_of(tree)

            def entered(
                group_input: bpy.types.NodeGroupInput, nodes: Mapping[tuple[type[bpy.types.Node], tuple[tuple[RnaPath, Value], ...]], bpy.types.Node]
            ) -> Outcome[tuple[tuple[StockInput, StockSpec], ...]]:
                def read(stock: StockInput) -> Outcome[tuple[StockInput, StockSpec]]:
                    def described(link: bpy.types.NodeLink | None) -> Outcome[tuple[StockInput, StockSpec]]:
                        source = option.of_optional(link).bind(lambda held: option.of_optional(held.from_socket))
                        match source.bind(lambda socket: catch(interface.items_tree.__getitem__, exception=KeyError)(socket.identifier).to_option()).to_optional():
                            case bpy.types.NodeTreeInterfaceSocket() as socket:
                                return subclass(bpy.types.NodeSocket, socket.bl_socket_idname).map(lambda kind: (stock, read_spec(socket, kind)))
                            case _:
                                return Error(Fault.of(Reason.ABSENT, stock.node, member=stock.input))

                    return (
                        socket_at(nodes[stock.node, stock.members].inputs, stock.input)
                        .bind(
                            lambda target: catch(tree.links.new, exception=RuntimeError)(group_input.outputs[-1], target, handle_dynamic_sockets=True).map_error(
                                partial(Fault.of, HostReason.REFUSED, stock.node, member=stock.input)
                            )
                        )
                        .bind(described)
                    )

                return accumulated(map(read, batch))

            configurations = tuple(dict.fromkeys((stock.node, stock.members) for stock in batch))

            def configured(kind: type[bpy.types.Node], members: tuple[tuple[RnaPath, Value], ...]) -> Outcome[bpy.types.Node]:
                return created(tree, kind).bind(lambda node: assigned(node, dict(members)).map(lambda _: node))

            return joined(entered, created(tree, bpy.types.NodeGroupInput), accumulated(starmap(configured, configurations)).map(lambda nodes: dict(zip(configurations, nodes, strict=True))))

        return new_group(tree_kind, ".stock").bind(inspect_batch)


def read_spec(item: bpy.types.NodeTreeInterfaceSocket, kind: type[bpy.types.NodeSocket], /) -> StockSpec:
    """Reads transferable host properties from a native interface socket."""

    def read(name: str) -> Value:
        return Descriptor.resolve(item, (name,), bpy.types.Property).map(lambda descriptor: descriptor.read(item)).default_value(None)

    low, high = read("min_value"), read("max_value")
    return StockSpec(
        kind=kind, description=item.description, min_value=low if isinstance(low, int | float) else None, max_value=high if isinstance(high, int | float) else None, default_value=read("default_value")
    )


@cache
def template_kind(stock: StockInput, /) -> type[bpy.types.NodeSocket]:
    """Reads a static declaration when available, otherwise resolves the configured native socket."""
    match static_kind(stock.node, stock.input, output=False) if not stock.members else None:
        case type() as kind:
            return kind
        case _:
            match resolve_stocks((stock,)):
                case Ok(specs):
                    return specs[stock].kind
                case Error(faults):
                    raise LookupError(stock, faults)


@cache
def static_kind(node: type[bpy.types.Node], address: str | int, /, *, output: bool) -> type[bpy.types.NodeSocket] | None:
    """Reads a static socket template when the native node exposes one."""
    template: Callable[[int], bpy.types.NodeInternalSocketTemplate | None] | None = getattr(node, "output_template" if output else "input_template", None)
    if template is None:
        return None
    if isinstance(address, int):
        held = template(address)
        return SOCKET_BY_TEMPLATE.get(held.type) if held is not None else None
    templates = tuple(item for item in takewhile(lambda item: item is not None, map(template, count())) if item is not None and item.type in SOCKET_BY_TEMPLATE)
    exact = next((item for item in templates if item.identifier == address), None)
    match exact or next((item for item in templates if item.name == address), None):
        case bpy.types.NodeInternalSocketTemplate(type=kind):
            return SOCKET_BY_TEMPLATE[kind]
        case _:
            return None


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["STOCK_INPUTS", "StockInput", "StockSpec", "resolve_stocks", "static_kind", "template_kind"]
