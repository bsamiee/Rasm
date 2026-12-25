"""Build group definitions from expressions or callable bodies."""

from collections.abc import Callable, Mapping
from enum import Enum
from functools import cache, cached_property, partial
import inspect
from types import FunctionType, MappingProxyType
from typing import get_type_hints, Protocol

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec

from rasm.datablocks.ids.marks import Key
from rasm.datablocks.ids.references import IdName
from rasm.nodes.expressions.choices import menu
from rasm.nodes.expressions.lowering import lower_expressions
from rasm.nodes.expressions.placement import group_input, place_group
from rasm.nodes.expressions.terms import Expr, Term, widest
from rasm.nodes.graphs.content import Content
from rasm.nodes.graphs.topology import encode, End, Graph, GraphTree, INPUTS, Members, Node, NodeGroup, OUTPUTS, RESULT
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.records import bound, controls, item_key, parts
from rasm.nodes.interfaces.stock import StockInput
from rasm.records.faults import Outcome
from rasm.records.stores import content_hash

# --- [TYPES] ----------------------------------------------------------------------------


class Body[**P](Protocol):
    """Named function `grouped` declares as a group, read by its name and declaring module."""

    __name__: str
    __module__: str

    def __call__(self, *args: P.args, **kwargs: P.kwargs) -> Term | Mapping[Key, Term]:
        """Builds the group outputs over its input expressions."""


class Recipe(msgspec.Struct, frozen=True, eq=False, dict=True):
    """Records given to a group by parameter name, equal to others that differ in the values of their controls alone."""

    records: Mapping[str, object]

    @cached_property
    def form(self) -> bytes:
        """Digest of the classes, their order, and the values that shape the graph."""

        def shaped(value: object) -> object:
            match value:
                case Content():
                    return value.digest_form
                case msgspec.Struct() | tuple():
                    return (type(value).__module__, type(value).__qualname__, tuple((part.name, None if part.socket.is_some() else shaped(part.value)) for part in parts(value)))
                case FunctionType():
                    return (value.__module__, value.__qualname__)
                case Enum(name=name):
                    return (type(value).__qualname__, name)
                case _:
                    return value

        return content_hash(Recipe, encode({name: shaped(value) for name, value in self.records.items()}))

    def __eq__(self, other: object) -> bool:
        """Whether both build the same graph."""
        return isinstance(other, Recipe) and self.form == other.form

    def __hash__(self) -> int:
        """Hash of the form."""
        return hash(self.form)


class Group[**P](msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Owned group `grouped` declares from one body, placed by calling it like the body.

    A parameter given a record, or a tuple of records, is a panel holding a socket for each
    control. The body receives the same record with every control reading its socket, and
    records of other classes, order or fixed values get a definition of their own.
    """

    body: Body[P]
    __signature__: inspect.Signature
    definition: Callable[[Recipe], NodeGroup]

    @cached_property
    def group(self) -> NodeGroup:
        """Definition over the parameters' default records, lowered once on first use."""
        return self.definition(self._recipe({}))

    def __call__(self, *args: P.args, **kwargs: P.kwargs) -> Expr:
        """Places the group node over arguments bound like the body, read at its first output."""
        return self._placed(None, self.__signature__.bind(*args, **kwargs).arguments)

    def output(self, key: Key, /, *args: P.args, **kwargs: P.kwargs) -> Expr:
        """Places the group node over arguments bound like the body, read at the output of `key`."""
        return self._placed(key, self.__signature__.bind(*args, **kwargs).arguments)

    def _recipe(self, arguments: Mapping[str, object], /) -> Recipe:
        stated = {name: arguments.get(name, parameter.default) for name, parameter in self.__signature__.parameters.items()}
        return Recipe({name: value for name, value in stated.items() if recorded(value)})

    def _placed(self, key: Key | None, arguments: Mapping[str, object], /) -> Expr:
        group = self.definition(self._recipe(arguments))
        inputs = {
            name: value
            for given, argument in arguments.items()
            for name, value in (((control, part.value) for control, part in controls(argument, given)) if recorded(argument) else ((given, argument),))
            if value is not None and not isinstance(value, Content)
        }
        read = next(group.interface.socket_items("OUTPUT")).key if key is None else key
        return place_group(group, {name: MenuItem.of(value).name if isinstance(value, Enum) else value for name, value in inputs.items()}, read)


# --- [OPERATIONS] -----------------------------------------------------------------------


def recorded(value: object, /) -> bool:
    """Whether a parameter's value is a record or tuple of records, whose controls take a panel."""
    match value:
        case Expr() | End() | Content() | IdName():
            return False
        case tuple():
            return any(isinstance(item, msgspec.Struct) or callable(item) for item in value)
        case _:
            return isinstance(value, msgspec.Struct)


def build_group(
    key: Key, interface: Interface, outputs: Mapping[Key, Term], kind: type[GraphTree], /, *, name: Option[str] = NOTHING, members: Members = MappingProxyType({})
) -> Outcome[NodeGroup]:
    """Builds group outputs and anchors otherwise unused native menus."""
    entered = {INPUTS: Node(kind=bpy.types.NodeGroupInput)} if interface.inputs or interface.panels else {}
    output = Expr(kind=bpy.types.NodeGroupOutput, inputs=tuple(outputs.items()), members={"is_active_output": True}, key=Some(OUTPUTS))
    stocks = {socket.key: socket.kind for socket in interface.socket_items("INPUT")}

    def assemble(resolved: Interface, body: Graph, /) -> Outcome[NodeGroup]:
        read = frozenset(link.source.socket for link in body.links if link.source.node == INPUTS)

        def anchor(socket: Socket, /) -> tuple[Expr, ...]:
            source = End(node=INPUTS, socket=socket.key)
            match stocks.get(socket.key), socket.base, socket.items:
                case StockInput(node=node, input=member, members=settings), bpy.types.NodeSocketMenu, _:
                    return (Expr(kind=node, inputs=((member, source),), members=dict(settings)).keyed(item_key(INPUTS, socket.key)),)
                case _, _, (_, *_) as items:
                    return (menu(source, dict.fromkeys(items, 0.0)).keyed(item_key(INPUTS, socket.key)),)
                case _:
                    return ()

        return (
            lower_expressions(kind, *(item for socket in resolved.socket_items("INPUT") if socket.key not in read for item in anchor(socket)))
            .bind(lambda selected: Graph.merged(kind, (body, selected), nodes=entered.items(), members=members))
            .map(lambda graph: NodeGroup(key=key, name=name.default_with(lambda: bpy.path.display_name(key)), interface=resolved, graph=graph))
        )

    return interface.resolved().bind(lambda resolved: lower_expressions(kind, output).bind(partial(assemble, resolved)))


def grouped[**P](
    *, kind: type[GraphTree], key: Option[Key] = NOTHING, name: Option[str] = NOTHING, panels: Mapping[Key, tuple[Key, ...]] = MappingProxyType({}), members: Members = MappingProxyType({})
) -> Callable[[Body[P]], Group[P]]:
    """Declares an owned group from a callable, each record among its parameters a panel, and `panels` grouping other inputs by name."""

    def compiled(body: Body[P], signature: inspect.Signature, recipe: Recipe) -> NodeGroup:
        body_name = body.__name__.lstrip("_")
        base = key.default_with(lambda: item_key(body.__module__.rpartition(".")[2].lstrip("_"), body_name))
        usual = Recipe({held.name: held.default for held in signature.parameters.values() if held.name in recipe.records})
        hints = get_type_hints(body, include_extras=True)

        def declared(held: inspect.Parameter) -> Socket:
            default = None if held.default is inspect.Parameter.empty else held.default
            return Socket.of(held.name, hints.get(held.name, float), default).default_with(lambda: Socket(key=held.name, kind=bpy.types.NodeSocketFloat, default_value=default))

        def exposed(item: Key, term: Term) -> Socket:
            shape = widest(term)
            port = Socket.of(item, hints.get("return", shape) if item == RESULT and not isinstance(result, Mapping) else shape).default_with(lambda: Socket(key=item, kind=shape))
            return msgspec.structs.replace(port, structure_type=term.structure_type) if isinstance(term, Expr) and term.structure_type != "AUTO" else port

        records = {name: InterfacePanel.of(name, value) for name, value in recipe.records.items()}
        inputs = {held.name: declared(held) for held in signature.parameters.values() if held.name not in records}
        read = {socket.key: group_input(socket) for socket in (*inputs.values(), *Interface(panels=tuple(records.values())).socket_items("INPUT"))}
        arguments = {name: bound(recipe.records[name], read, name) if name in records else read[name] for name in signature.parameters}
        given = inspect.BoundArguments(signature, arguments)
        result = body(*given.args, **given.kwargs)
        outputs = result if isinstance(result, Mapping) else {RESULT: result}
        apart = frozenset(socket for keys in panels.values() for socket in keys)
        interface = Interface(
            inputs=tuple(socket for name, socket in inputs.items() if name not in apart),
            outputs=tuple(exposed(item, term) for item, term in outputs.items()),
            panels=(*(InterfacePanel(key=panel, inputs=tuple(map(inputs.__getitem__, keys))) for panel, keys in panels.items()), *records.values()),
        )
        owned = base if recipe == usual else f"{base}_{recipe.form.hex()[:16]}"
        match build_group(owned, interface, outputs, kind, name=name.or_else_with(lambda: Some(bpy.path.display_name(key.default_value(body_name)))), members=members):
            case Ok(group):
                return group
            case Error(faults):
                raise LookupError(owned, faults)

    def group(body: Body[P]) -> Group[P]:
        signature = inspect.signature(body)
        return Group(body=body, __signature__=signature, definition=cache(partial(compiled, body, signature)))

    return group


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Body", "Group", "build_group", "grouped"]
