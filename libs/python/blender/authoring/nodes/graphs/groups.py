"""Build group definitions from expressions or callable bodies."""

from collections.abc import Callable, Mapping
from functools import cached_property, partial
import inspect
from types import MappingProxyType
from typing import get_args, get_origin, get_type_hints, Protocol, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec
from typing_inspection.introspection import AnnotationSource, inspect_annotation

from rasm.datablocks.ids.marks import Key
from rasm.nodes.expressions.choices import menu
from rasm.nodes.expressions.lowering import lower_expressions
from rasm.nodes.expressions.placement import group_input, place_group
from rasm.nodes.expressions.terms import Expr, Term, widest
from rasm.nodes.graphs.topology import End, Graph, GraphTree, INPUTS, Members, Node, NodeGroup, OUTPUTS, RESULT
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.records import item_key
from rasm.nodes.interfaces.stock import StockInput, StockSpec
from rasm.records.faults import Outcome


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
        return place_group(self.group, self.__signature__.bind(*args, **kwargs).arguments, key)


def build_group(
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
            lower_expressions(kind, *(item for socket in unread for item in anchor(socket)))
            .bind(lambda selected: Graph.merged(kind, (entered, body, selected)))
            .map(lambda graph: NodeGroup(key=key, name=name.default_with(lambda: bpy.path.display_name(key)), interface=resolved, graph=graph))
        )

    return interface.resolved(stocks=stocks).bind(lambda resolved: lower_expressions(kind, output).bind(partial(assemble, resolved)))


def grouped[**P](
    *, kind: type[GraphTree], key: Option[Key] = NOTHING, name: Option[str] = NOTHING, panels: Mapping[Key, tuple[Key, ...]] = MappingProxyType({}), members: Members = MappingProxyType({})
) -> Callable[[Body[P]], Group[P]]:
    """Declares an owned group from a callable, with optional panels grouping its named inputs."""
    grouped_inputs = frozenset(socket for keys in panels.values() for socket in keys)

    def compile_group(body: Body[P], signature: inspect.Signature) -> NodeGroup:
        body_name = body.__name__.lstrip("_")
        owned_key = key.default_with(lambda: item_key(body.__module__.rpartition(".")[2].lstrip("_"), body_name))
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
        display_name = name.or_else_with(lambda: Some(bpy.path.display_name(key.default_value(body_name))))
        match build_group(owned_key, interface, outputs, kind, name=display_name, members=members):
            case Ok(group):
                return group
            case Error(faults):
                raise LookupError(owned_key, faults)

    def declared(body: Body[P]) -> Group[P]:
        signature = inspect.signature(body)
        return Group(body=body, __signature__=signature, _build=partial(compile_group, body, signature))

    return declared


__all__ = ["Body", "Group", "build_group", "grouped"]
