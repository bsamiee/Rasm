"""Owned node groups built from expressions and callable bodies."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import cached_property, partial
import inspect
from types import MappingProxyType
from typing import get_args, get_origin, get_type_hints, Protocol, TYPE_CHECKING, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.extra.result import catch
import msgspec
from typing_inspection.introspection import AnnotationSource, inspect_annotation

from rasm.records.faults import accumulated, Fault, Outcome, typed

from ..commands.native import called
from ..data.ids.ownership import retained
from ..data.lifecycle.identity import Identity, Key
from ..data.rna.descriptors import Scalar, Value, written
from ..errors import HostReason
from .addressing import InterfaceKeys, runtime_socket
from .expressions import lowered
from .graph import End, Graph, GraphTree, INPUTS, Members, Node, OUTPUTS, RESULT
from .interface import Interface, InterfacePanel, item_key, Socket
from .reconcile import made, NodeGroup
from .stock import StockInput, StockSpec
from .terms import Expr, group_input, menu, Term, widest

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] -------------------------------------------------------------------------------


class Body[**P](Protocol):
    """Named function `grouped` declares as a group, read by its name and declaring module."""

    __name__: str
    __module__: str

    def __call__(self, *args: P.args, **kwargs: P.kwargs) -> Term | Mapping[Key, Term]:
        """Builds the group outputs over its input expressions."""


class Group[**P](msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Owned group `grouped` declares from one body, placed by calling it like the body."""

    body: Body[P]
    __signature__: inspect.Signature
    _build: Callable[[], NodeGroup]

    @cached_property
    def group(self) -> NodeGroup:
        """Resolves native sockets and lowers the body once on first use."""
        return self._build()

    def __call__(self, *args: P.args, **kwargs: P.kwargs) -> Expr:
        """Places the group node over arguments bound like the body, read at its first output."""
        return self.output(next(self.group.interface.socket_items("OUTPUT")).key, *args, **kwargs)

    def output(self, key: Key, /, *args: P.args, **kwargs: P.kwargs) -> Expr:
        """Places the group node over arguments bound like the body, read at the output of `key`."""
        return placed(self.group, self.__signature__.bind(*args, **kwargs).arguments, key)


# --- [OPERATIONS] ---------------------------------------------------------------------------


def built(
    key: Key,
    interface: Interface,
    outputs: Mapping[Key, Term],
    kind: type[GraphTree],
    /,
    *,
    name: Option[str] = NOTHING,
    stocks: dict[StockInput, StockSpec] | None = None,
    members: Members = MappingProxyType({}),
) -> Outcome[NodeGroup]:
    """Builds group outputs and anchors otherwise unused native menus."""
    entered = Graph(kind=kind, members=members, nodes={INPUTS: Node(kind=bpy.types.NodeGroupInput)} if interface.inputs or interface.panels else {})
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
            .bind(lambda selected: Graph.merged(kind, (entered, body, selected)))
            .map(lambda graph: NodeGroup(key=key, name=name.default_with(lambda: bpy.path.display_name(key)), interface=resolved, graph=graph))
        )

    return interface.resolved(stocks=stocks).bind(lambda resolved: lowered(kind, output).bind(partial(assemble, resolved)))


def placed(group: NodeGroup, inputs: Mapping[Key, Term], output: Key) -> Expr:
    """Places a group node pointed at the group over operands by input item key, read at one output item."""
    socket = {socket.key: socket for socket in group.interface.socket_items("OUTPUT")}[output]
    return Expr(kind=bpy.types.ShaderNodeGroup, inputs=tuple(inputs.items()), content=Some(group), socket=output, socket_type=socket.refined, structure_type=socket.structure_type or "AUTO")


def _inputs[V](tree: bpy.types.NodeTree, identity: Identity, values: Mapping[Key, V], /) -> Outcome[tuple[tuple[str, V], ...]]:
    interface = InterfaceKeys.of(tree, identity)
    return accumulated(interface.socket(key).map(lambda socket: (socket.identifier, value)) for key, value in values.items())


def modified(
    group: NodeGroup | bpy.types.GeometryNodeTree,
    owner: bpy.types.Object,
    identity: Identity,
    inputs: Mapping[Key, Value | bpy.types.ID] = MappingProxyType({}),
    /,
    *,
    name: str | None = None,
    scope: Option[ExitStack] = NOTHING,
) -> Outcome[bpy.types.NodesModifier]:
    """Attaches a declared or existing Geometry Nodes group with values by input key."""
    with ExitStack() as rollback:

        def attached(tree: bpy.types.GeometryNodeTree, values: tuple[tuple[str, Value | bpy.types.ID], ...], /) -> Outcome[bpy.types.NodesModifier]:
            def bound(modifier: bpy.types.NodesModifier, /) -> Outcome[bpy.types.NodesModifier]:
                rollback.callback(owner.modifiers.remove, modifier)
                return (
                    written(modifier, ("node_group",), tree)
                    .bind(lambda _: accumulated(runtime_socket(modifier, key).bind(lambda socket: written(socket, ("value",), value)) for key, value in values))
                    .map(lambda _: modifier)
                )

            created = catch(owner.modifiers.new, exception=RuntimeError)(name or group.name, "NODES").map_error(partial(Fault.of, HostReason.REFUSED, owner))
            return created.bind(partial(typed, bpy.types.NodesModifier, owner)).bind(bound)

        resolved = Ok(group) if isinstance(group, bpy.types.GeometryNodeTree) else made(group, identity, scope=Some(rollback)).bind(partial(typed, bpy.types.GeometryNodeTree, group.key))
        return retained(resolved.bind(lambda tree: _inputs(tree, identity, inputs).bind(partial(attached, tree))), rollback, scope)


def executed(
    tree: bpy.types.GeometryNodeTree, identity: Identity, inputs: Mapping[Key, Scalar | tuple[Scalar, ...] | bpy.types.ID], /, *, override: Option[bpy.types.ContextTempOverride] = NOTHING
) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
    """Executes a native Geometry Nodes tool using its declared or native input identifiers."""
    identifier = tree.node_tool_idname
    register = catch(bpy.types.WindowManager.register_node_group_operators, exception=RuntimeError)
    return _inputs(tree, identity, inputs).bind(
        lambda values: (
            register()
            .map_error(partial(Fault.of, HostReason.REFUSED, tree, member=identifier))
            .bind(lambda _: called(identifier, {"inputs": {key: {"value": value.name if isinstance(value, bpy.types.ID) else value} for key, value in values}}, override=override))
        )
    )


def grouped[**P](
    *, kind: type[GraphTree], key: Option[Key] = NOTHING, panels: Mapping[Key, tuple[Key, ...]] = MappingProxyType({}), members: Members = MappingProxyType({})
) -> Callable[[Body[P]], Group[P]]:
    """Declares an owned group from a callable, with optional panels grouping its named inputs."""
    grouped_inputs = frozenset(socket for keys in panels.values() for socket in keys)

    def compile_group(body: Body[P], signature: inspect.Signature) -> NodeGroup:
        name = body.__name__.lstrip("_")
        owned_key = key.default_with(lambda: item_key(body.__module__.rpartition(".")[2].lstrip("_"), name))
        hints = {param: inspect_annotation(annotation, annotation_source=AnnotationSource.ANY, unpack_type_aliases="eager") for param, annotation in get_type_hints(body, include_extras=True).items()}

        def parameter(held: inspect.Parameter) -> Socket:
            hinted = hints.get(held.name)
            annotation, settings = (float, ()) if hinted is None else (hinted.type, hinted.metadata)
            scalars = (bool, int, float, str)
            native = tuple(kind for kind in get_args(annotation) if kind in scalars)
            shape = annotation if annotation in scalars or get_origin(annotation) is tuple else native[0] if len(native) == 1 else float
            value = None if held.default is inspect.Parameter.empty else held.default
            return Socket.of(held.name, shape, value, metadata=settings).value

        def mapped(result: Term | Mapping[Key, Term], /) -> TypeIs[Mapping[Key, Term]]:
            return isinstance(result, Mapping)

        declared_inputs = {held.name: parameter(held) for held in signature.parameters.values()}
        bound = inspect.BoundArguments(signature, {name: group_input(socket) for name, socket in declared_inputs.items()})
        result = body(*bound.args, **bound.kwargs)
        annotation = hints.get("return")
        metadata = () if annotation is None else annotation.metadata
        outputs, metadata = (result, ()) if mapped(result) else ({RESULT: result}, metadata)
        refined = next((kind for kind in metadata if isinstance(kind, type) and issubclass(kind, bpy.types.NodeSocket)), None)

        interface = Interface(
            inputs=tuple(socket for socket in declared_inputs.values() if socket.key not in grouped_inputs),
            outputs=tuple(
                Socket(key=item, kind=refined or widest(term), structure_type=term.structure_type if isinstance(term, Expr) and term.structure_type != "AUTO" else None)
                for item, term in outputs.items()
            ),
            panels=tuple(InterfacePanel(key=panel, inputs=tuple(map(declared_inputs.__getitem__, keys))) for panel, keys in panels.items()),
        )
        match built(owned_key, interface, outputs, kind, name=Some(bpy.path.display_name(key.default_value(name))), members=members):
            case Ok(group):
                return group
            case Error(faults):
                raise LookupError(owned_key, faults)

    def declared(body: Body[P]) -> Group[P]:
        signature = inspect.signature(body)
        return Group(body=body, __signature__=signature, _build=partial(compile_group, body, signature))

    return declared


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["Group", "built", "executed", "grouped", "modified", "placed"]
