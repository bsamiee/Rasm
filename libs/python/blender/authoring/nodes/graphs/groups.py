"""Build group definitions from expressions or callable bodies."""

from collections.abc import Callable, Mapping
from dataclasses import dataclass, field
from enum import Enum
from functools import cache, cached_property, partial
import inspect
from itertools import starmap
from pkgutil import resolve_name
from types import FunctionType, MappingProxyType
from typing import get_type_hints, Protocol, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec

from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.choices import menu
from rasm.nodes.expressions.lowering import lower_expressions
from rasm.nodes.expressions.placement import group_input, place_group
from rasm.nodes.expressions.terms import Expr, Term, widest
from rasm.nodes.graphs.content import Content
from rasm.nodes.graphs.topology import encode, End, Graph, INPUTS, Members, Node, NodeGroup, OUTPUTS, RESULT
from rasm.nodes.interfaces.declarations import Interface, shown
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.ports import Socket, value_types
from rasm.nodes.interfaces.records import item_key, Part, parts
from rasm.nodes.interfaces.stock import StockInput
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash

# --- [TYPES] ----------------------------------------------------------------------------


class Body[**P](Protocol):
    """Named function `grouped` declares as a group, read by its name and declaring module."""

    __name__: str
    __module__: str

    def __call__(self, *args: P.args, **kwargs: P.kwargs) -> Term | Mapping[Identifier, Term]:
        """Builds the group outputs over its input expressions."""


@dataclass(frozen=True)
class Recipe:
    """Parameters a definition is built over, `variant` telling apart those that build another graph."""

    parameters: tuple[Part, ...] = field(compare=False)
    variant: str = ""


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
        """Definition over the parameters' defaults, lowered once on first use."""
        return self.definition(Recipe(self.parameters))

    @cached_property
    def parameters(self) -> tuple[Part, ...]:
        """Parameters at their defaults, an input socket for each that takes an expression or holds a value."""
        hints = get_type_hints(self.body, include_extras=True)

        def declared(held: inspect.Parameter, /) -> Part:
            hint, default = hints.get(held.name, float), None if held.default is inspect.Parameter.empty else held.default
            part = Part.of(held.name, default, hint)
            linked = part.socket.is_none() and any(kind in {Expr, End} for kind, _ in value_types(hint))
            return msgspec.structs.replace(part, socket=Some(Socket(key=held.name, kind=bpy.types.NodeSocketFloat, default_value=default))) if linked else part

        return tuple(map(declared, self.__signature__.parameters.values()))

    def __call__(self, *args: P.args, **kwargs: P.kwargs) -> Expr:
        """Places the group node over arguments bound like the body, read at its first output."""
        return self._placed(None, self.__signature__.bind(*args, **kwargs).arguments)

    def output(self, key: Identifier, /, *args: P.args, **kwargs: P.kwargs) -> Expr:
        """Places the group node over arguments bound like the body, read at the output of `key`."""
        return self._placed(key, self.__signature__.bind(*args, **kwargs).arguments)

    def _placed(self, key: Identifier | None, arguments: Mapping[str, object], /) -> Expr:
        given = {part.name: msgspec.structs.replace(part, value=arguments[part.name]) for part in self.parameters if part.name in arguments}
        fixed = (part for part in self.parameters if part.name in given and (part.socket.is_none() or isinstance(given[part.name].value, Content)))
        forms = {part.name: form for part in fixed if (form := shaped(given[part.name])) != shaped(part)}
        variant = f"_{content_hash(Recipe, encode(forms)).hex()[:16]}" if forms else ""
        group = self.definition(Recipe(tuple(given[part.name] if part.name in forms else part for part in self.parameters), variant))
        inputs = {name: operand(control) for part in given.values() for name, control in part.controls() if control.value is not None and not isinstance(control.value, Content)}
        return place_group(group, inputs, next(group.interface.socket_items("OUTPUT")).key if key is None else key)


# --- [OPERATIONS] -----------------------------------------------------------------------


def shaped(part: Part, /) -> object:
    """What of a part shapes the graph: a value no socket holds, and the content or absence of one no placement can pass."""
    match part.value:
        case Content() as content:
            return part.name, content.digest_form
        case value if part.socket.is_some():
            return part.name, value is None
        case Expr() | End():
            raise TypeError(f"{part.name} takes an expression and states no socket class")
        case msgspec.Struct() | tuple() as held if not isinstance(held, IdName):
            return part.name, type(held).__module__, type(held).__qualname__, tuple(map(shaped, parts(held, part.annotation)))
        case FunctionType(__module__=module, __qualname__=title) as function if resolve_name(f"{module}:{title}") is function:
            return part.name, module, title
        case Enum(name=name) as member:
            return part.name, type(member).__qualname__, name
        case value:
            return part.name, value


def operand(control: Part, /) -> Term:
    """Term a placement gives a control's socket."""

    def literal(value: object) -> TypeIs[Value]:
        return all(isinstance(lane, bool | int | float | str | IdName) for lane in (value if isinstance(value, tuple) else (value,)))

    match control.value:
        case Enum() as choice:
            return MenuItem.of(choice).name
        case Expr() | End() as term:
            return term
        case value if literal(value):
            return value
        case value:
            raise TypeError(f"{control.name} takes a value or an expression, not {value!r}")


def build_group(
    key: Identifier, interface: Interface, outputs: Mapping[Identifier, Term], kind: type[bpy.types.NodeTree], /, *, name: Option[str] = NOTHING, members: Members = MappingProxyType({})
) -> Outcome[NodeGroup]:
    """Builds group outputs and anchors otherwise unused native menus."""
    entered = {INPUTS: Node(kind=bpy.types.NodeGroupInput)} if interface.inputs or interface.panels else {}
    output = Expr(kind=bpy.types.NodeGroupOutput, inputs=tuple(outputs.items()), members={"is_active_output": True}, key=Some(OUTPUTS))

    def anchor(stated: Socket, socket: Socket, /) -> tuple[Expr, ...]:
        source = End(node=INPUTS, socket=socket.key)
        match stated.kind, socket.base, socket.items:
            case StockInput(node=node, input=member, members=settings), bpy.types.NodeSocketMenu, _:
                return (Expr(kind=node, inputs=((member, source),), members=dict(settings)).keyed(item_key(INPUTS, socket.key)),)
            case _, _, (_, *_) as items:
                return (menu(source, dict.fromkeys(items, 0.0)).keyed(item_key(INPUTS, socket.key)),)
            case _:
                return ()

    def assemble(resolved: Interface, body: Graph, /) -> Outcome[NodeGroup]:
        read = frozenset(link.source.socket for link in body.links if link.source.node == INPUTS)
        pairs = zip(interface.socket_items("INPUT"), resolved.socket_items("INPUT"), strict=True)
        return (
            lower_expressions(kind, *(item for stated, socket in pairs if socket.key not in read for item in anchor(stated, socket)))
            .bind(lambda selected: Graph.merged(kind, (body, selected), nodes=entered.items(), members=members))
            .map(lambda graph: NodeGroup(key=key, name=name.default_with(lambda: bpy.path.display_name(key)), interface=resolved, graph=graph))
        )

    return interface.resolved().bind(lambda resolved: lower_expressions(kind, output).bind(partial(assemble, resolved)))


def grouped[**P](*, kind: type[bpy.types.NodeTree], key: Option[Identifier] = NOTHING, name: Option[str] = NOTHING, members: Members = MappingProxyType({})) -> Callable[[Body[P]], Group[P]]:
    """Declares an owned group from a callable, each record among its parameters a panel."""

    def mapped(result: Term | Mapping[Identifier, Term]) -> TypeIs[Mapping[Identifier, Term]]:
        return isinstance(result, Mapping)

    def compiled(body: Body[P], signature: inspect.Signature, recipe: Recipe) -> NodeGroup:
        title = body.__name__.lstrip("_")
        owned = f"{key.default_with(lambda: item_key(body.__module__.rpartition('.')[2].lstrip('_'), title))}{recipe.variant}"
        entered = shown(recipe.parameters)
        read = {socket.key: group_input(socket) for socket in entered.socket_items("INPUT")}
        given = inspect.BoundArguments(signature, {part.name: part.bound(read) for part in recipe.parameters})
        result = body(*given.args, **given.kwargs)
        outputs = result if mapped(result) else {RESULT: result}
        hint = None if outputs is result else get_type_hints(body, include_extras=True).get("return")

        def exposed(item: Identifier, term: Term) -> Socket:
            shape = widest(term)
            port = Socket.of(item, shape if hint is None else hint).default_with(lambda: Socket(key=item, kind=shape))
            return msgspec.structs.replace(port, structure_type=term.structure_type) if isinstance(term, Expr) and term.structure_type != "AUTO" else port

        interface = msgspec.structs.replace(entered, outputs=tuple(starmap(exposed, outputs.items())))
        match build_group(owned, interface, outputs, kind, name=name.or_else_with(lambda: Some(bpy.path.display_name(key.default_value(title)))), members=members):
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
