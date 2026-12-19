"""Owned node groups built from expressions and callable bodies."""

from collections.abc import Callable, Mapping
from functools import cached_property, partial
import inspect
from types import MappingProxyType
from typing import Annotated, get_type_hints, Protocol, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec
from typing_inspection.introspection import AnnotationSource, inspect_annotation

from rasm.records.faults import accumulated, Fault, Outcome

from ..commands.native import called
from ..data.lifecycle.identity import Identity, Key
from ..errors import HostReason
from .addressing import InterfaceKeys
from .expressions import lowered
from .graph import End, Graph, GraphTree, INPUTS, Node, OUTPUTS, RESULT
from .interface import Interface, InterfacePanel, item_key, Socket
from .reconcile import NodeGroup
from .stock import StockInput, StockSpec
from .terms import Expr, group_input, menu, Scalar, Term, widest

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] -------------------------------------------------------------------------------


class Body[**P](Protocol):
    """Named function `grouped` declares as a group, read by its name and declaring module."""

    __name__: str
    __module__: str

    def __call__(self, *args: P.args, **kwargs: P.kwargs) -> Scalar | Mapping[Key, Expr]:
        """Builds the group outputs over its input expressions."""


class Group[**P](msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Owned group `grouped` declares from one body, placed by calling it like the body."""

    body: Body[P]
    group: NodeGroup

    @cached_property
    def _signature(self) -> inspect.Signature:
        return inspect.signature(self.body)

    def __call__(self, *args: P.args, **kwargs: P.kwargs) -> Expr:
        """Places the group node over arguments bound like the body, read at its first output."""
        return self.output(next(self.group.interface.socket_items("OUTPUT")).key, *args, **kwargs)

    def output(self, key: Key, /, *args: P.args, **kwargs: P.kwargs) -> Expr:
        """Places the group node over arguments bound like the body, read at the output of `key`."""
        bound = self._signature.bind(*args, **kwargs)
        bound.apply_defaults()
        return placed(self.group, bound.arguments, key)


# --- [OPERATIONS] ---------------------------------------------------------------------------


def built(
    key: Key, interface: Interface, outputs: Mapping[Key, Term], kind: type[GraphTree], /, *, name: Option[str] = NOTHING, stocks: dict[StockInput, StockSpec] | None = None
) -> Outcome[NodeGroup]:
    """Builds group outputs and anchors otherwise unused native menus."""
    entered = (Graph(kind=kind, nodes={INPUTS: Node(kind=bpy.types.NodeGroupInput)}),) if interface.inputs or interface.panels else ()
    output = Expr(kind=bpy.types.NodeGroupOutput, inputs=tuple(outputs.items()), members={"is_active_output": True}, key=Some(OUTPUTS))

    def assemble(resolved: Interface, body: Graph, /) -> Outcome[NodeGroup]:
        read = frozenset(link.source.socket for link in body.links if link.source.node == INPUTS)
        stock_kinds = {socket.key: socket.kind for socket in interface.socket_items("INPUT") if isinstance(socket.kind, StockInput)}
        unread = (socket for socket in resolved.socket_items("INPUT") if socket.key not in read)

        def anchor(socket: Socket, /) -> tuple[Expr, ...]:
            source = End(node=INPUTS, socket=socket.key)
            match stock_kinds.get(socket.key), socket.base, socket.items:
                case StockInput(node=node, input=member, members=settings), bpy.types.NodeSocketMenu, _:
                    return (Expr(kind=node, inputs=((member, source),), members=dict(settings)).keyed(item_key(INPUTS, socket.key)),)
                case _, _, (first, *rest):
                    return (menu(source, dict.fromkeys((first, *rest), 0.0)).keyed(item_key(INPUTS, socket.key)),)
                case _:
                    return ()

        return (
            lowered(kind, *(item for socket in unread for item in anchor(socket)))
            .bind(lambda selected: Graph.merged(kind, (*entered, body, selected)))
            .map(lambda graph: NodeGroup(key=key, name=name.default_with(lambda: bpy.path.display_name(key)), interface=resolved, graph=graph))
        )

    return interface.resolved(stocks=stocks).bind(lambda resolved: lowered(kind, output).bind(partial(assemble, resolved)))


def placed(group: NodeGroup, inputs: Mapping[Key, Term], output: Key) -> Expr:
    """Places a group node pointed at the group over operands by input item key, read at one output item."""
    socket = {socket.key: socket for socket in group.interface.socket_items("OUTPUT")}[output]
    return Expr(kind=bpy.types.ShaderNodeGroup, inputs=tuple(inputs.items()), content=Some(group), socket=output, socket_type=socket.refined, structure_type=socket.structure_type or "AUTO")


def executed(
    tree: bpy.types.GeometryNodeTree,
    identity: Identity,
    inputs: Mapping[Key, bool | int | float | str | tuple[bool | int | float | str, ...] | bpy.types.ID],
    /,
    *,
    override: Option[bpy.types.ContextTempOverride] = NOTHING,
) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
    """Executes a native Geometry Nodes tool using its declared or native input identifiers."""
    interface = InterfaceKeys.of(tree, identity)
    identifier = tree.node_tool_idname
    register = catch(bpy.types.WindowManager.register_node_group_operators, exception=RuntimeError)
    return accumulated(interface.socket(key).map(lambda socket: (socket.identifier, {"value": value.name if isinstance(value, bpy.types.ID) else value})) for key, value in inputs.items()).bind(
        lambda rows: register().map_error(partial(Fault.of, HostReason.REFUSED, tree, member=identifier)).bind(lambda _: called(identifier, {"inputs": dict(rows)}, override=override))
    )


def grouped[**P](*, kind: type[GraphTree], key: Option[Key] = NOTHING, panels: Mapping[Key, tuple[Key, ...]] = MappingProxyType({})) -> Callable[[Body[P]], Group[P]]:
    """Declares an owned group from a callable, with optional panels grouping its named inputs."""
    grouped_inputs = frozenset(socket for keys in panels.values() for socket in keys)

    def declared(body: Body[P]) -> Group[P]:
        name = body.__name__.lstrip("_")
        owned_key = key.default_with(lambda: item_key(body.__module__.rpartition(".")[2].lstrip("_"), name))
        hints = get_type_hints(body, include_extras=True)
        metadata = {param: inspect_annotation(annotation, annotation_source=AnnotationSource.ANY, unpack_type_aliases="eager").metadata for param, annotation in hints.items()}
        signature = inspect.signature(body)

        def annotated(param: str) -> Option[type[bpy.types.NodeSocket]]:
            return option.of_optional(next((held for held in metadata.get(param, ()) if isinstance(held, type) and issubclass(held, bpy.types.NodeSocket)), None))

        def parameter(held: inspect.Parameter) -> Socket:
            settings = metadata.get(held.name, ())
            value = None if held.default is inspect.Parameter.empty else held.default
            return Socket.of(held.name, Annotated[float, *settings] if settings else float, value).value

        def assembled(inputs: tuple[Socket, ...]) -> Outcome[NodeGroup]:
            bound = inspect.BoundArguments(signature, {entry.key: group_input(entry.key, entry.refined, structure_type=entry.structure_type or "AUTO") for entry in inputs})
            match body(*bound.args, **bound.kwargs):
                case Expr() | End() | int() | float() as value:
                    outputs: Mapping[Key, Term] = {RESULT: value}
                    result = annotated("return")
                case values:
                    outputs = values
                    result = NOTHING
            sockets = {socket.key: socket for socket in inputs}
            interface = Interface(
                inputs=tuple(socket for socket in inputs if socket.key not in grouped_inputs),
                outputs=tuple(
                    Socket(key=item, kind=result.default_with(partial(widest, term)), structure_type=term.structure_type if isinstance(term, Expr) and term.structure_type != "AUTO" else None)
                    for item, term in outputs.items()
                ),
                panels=tuple(InterfacePanel(key=panel, inputs=tuple(sockets[member] for member in members)) for panel, members in panels.items()),
            )
            return built(owned_key, interface, outputs, kind, name=Some(bpy.path.display_name(key.default_value(name))))

        match assembled(tuple(map(parameter, signature.parameters.values()))):
            case Ok(group):
                return Group(body=body, group=group)
            case Error(faults):
                raise LookupError(owned_key, faults)

    return declared


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["Group", "built", "executed", "grouped", "placed"]
