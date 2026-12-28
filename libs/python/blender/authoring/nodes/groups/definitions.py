"""Group definitions, from expressions or from a function: an interface, a graph and the tree they are installed as."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from dataclasses import dataclass, field
from enum import Enum
from functools import cached_property, partial
import inspect
from itertools import starmap
from pkgutil import resolve_name
from types import FunctionType, MappingProxyType
from typing import get_type_hints, overload, Protocol, TypeIs

import bpy
from expression import Error, Ok
import msgspec

from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.conditions import menu_switch
from rasm.nodes.expressions.values import Expr, Input, socket_type_of
from rasm.nodes.groups.graphs import digest, Graph, GroupDefinition, INPUTS, Node, OUTPUTS, RESULT
from rasm.nodes.interfaces.controls import item_key, Part, parts
from rasm.nodes.interfaces.items import MenuItem
from rasm.nodes.interfaces.panels import Interface, shown
from rasm.nodes.interfaces.socket_types import StructureType
from rasm.nodes.interfaces.sockets import NodeInput, Socket, takes_expression
from rasm.nodes.settings.contents import EditorSettings, NodeContent
from rasm.nodes.trees.editing import new_group_node
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.layout import LOCATION
from rasm.nodes.trees.reconciliation import in_edit, Reconciliation
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier

# --- [TYPES] ----------------------------------------------------------------------------


class NodeGroup(GroupDefinition, frozen=True, kw_only=True):
    """Definition of a node group, shared by every node that uses it or made anew for each."""

    @staticmethod
    def of(
        key: Identifier, interface: Interface, outputs: Mapping[Identifier, Input], kind: type[bpy.types.NodeTree], /, *, name: str | None = None, members: Mapping[str, Value] = MappingProxyType({})
    ) -> Outcome["NodeGroup"]:
        """Builds the definition whose outputs are expressions over its inputs, each menu input anchored to its items where no output reads it."""
        entered = {INPUTS: Node(kind=bpy.types.NodeGroupInput)} if interface.inputs or interface.panels else {}
        output = Expr(kind=bpy.types.NodeGroupOutput, inputs=tuple(outputs.items()), members={"is_active_output": True}, key=OUTPUTS)

        def anchor(stated: Socket, socket: Socket, /) -> tuple[Expr, ...]:
            source = group_input(socket)
            match stated.kind, socket.base, socket.items:
                case NodeInput(node=node, input=member, members=settings), bpy.types.NodeSocketMenu, _:
                    return (Expr(kind=node, inputs=((member, source),), members=dict(settings)).keyed(item_key(INPUTS, socket.key)),)
                case _, _, (_, *_) as items:
                    return (menu_switch(source, dict.fromkeys(items, 0.0)).keyed(item_key(INPUTS, socket.key)),)
                case _:
                    return ()

        def assemble(resolved: Interface, body: Graph, /) -> Outcome[NodeGroup]:
            read = frozenset(link.source.socket for link in body.links if link.source.node == INPUTS)
            pairs = zip(interface.socket_items("INPUT"), resolved.socket_items("INPUT"), strict=True)
            return (
                Graph
                .of(kind, *(item for stated, socket in pairs if socket.key not in read for item in anchor(stated, socket)))
                .bind(lambda selected: Graph.merged(kind, (body, selected), nodes=entered.items(), members=members))
                .map(lambda graph: NodeGroup(key=key, name=bpy.path.display_name(key) if name is None else name, interface=resolved, graph=graph))
            )

        return interface.resolved().bind(lambda resolved: Graph.of(kind, output).bind(partial(assemble, resolved)))

    @staticmethod
    def read(tree: bpy.types.NodeTree, namespace: str, /) -> Outcome["NodeGroup"]:
        """Reads a group as it stands, made by hand or from a definition, down to the groups inside it.

        `reconcile_tree` with `adopt={key: tree.nodes[key] for key in group.graph.nodes}` takes a tree made
        by hand over as it is, and from then on a changed definition edits it as any other.

        Returns:
            The definition, whose keys are those a namespace declared, the name of any other node and the
            identifier of any other interface item. Two states of a group differ in the nodes whose hash
            in `graph.steps` differs.
        """
        return KeyedTree.of(tree, namespace).definition.map(lambda held: NodeGroup(**msgspec.structs.asdict(held)))

    # --- [NODES]

    def node(self, inputs: Mapping[Identifier, Input], output: Identifier, /) -> Expr:
        """Builds a group node over values by input key, read at one output key."""
        socket = {socket.key: socket for socket in self.interface.socket_items("OUTPUT")}[output]
        return Expr(
            kind=bpy.types.ShaderNodeGroup,
            inputs=tuple(inputs.items()),
            content=self,
            socket=output,
            socket_type=socket.refined,
            structure_type=socket.structure_type or "AUTO",
            region=None if self.single else object(),
        )

    # --- [TREES]

    @overload
    def install(self, namespace: str, /, *, source: bpy.types.ID | None = None, versioned: bool = False, scope: ExitStack | None = None) -> Outcome[bpy.types.NodeTree]: ...
    @overload
    def install[T](
        self, namespace: str, /, *, use: Callable[[bpy.types.NodeTree, ExitStack], Outcome[T]], source: bpy.types.ID | None = None, versioned: bool = False, scope: ExitStack | None = None
    ) -> Outcome[T]: ...
    def install[T](
        self,
        namespace: str,
        /,
        *,
        use: Callable[[bpy.types.NodeTree, ExitStack], Outcome[T]] | None = None,
        source: bpy.types.ID | None = None,
        versioned: bool = False,
        scope: ExitStack | None = None,
    ) -> Outcome[bpy.types.NodeTree | T]:
        """Makes the definition's tree, or brings the one a namespace holds up to date.

        Args:
            namespace: Name the tree is stored under.
            use: Work on the tree in the same edit, whose answer is returned.
            source: Data-block the tree is made for, each one having a tree of its own.
            versioned: Whether a tree in the file stays as it stands and a changed definition gets one of its own beside it, so a saved file keeps what it was made with.
            scope: Removes the data-blocks the edit made when it unwinds. A tree that was there keeps the edit.

        Returns:
            The answer of `use`, else the tree.
        """
        group = self.version() if versioned else self

        def installed(edit: Reconciliation, /) -> Outcome[bpy.types.NodeTree | T]:
            made = edit.make(group, source=source)
            return made.map(lambda result: result[0]) if use is None else made.bind(lambda result: use(result[0], edit.resources))

        return in_edit(namespace, installed, scope)

    def insert(
        self,
        tree: bpy.types.NodeTree,
        namespace: str,
        values: Mapping[Identifier, Value | bpy.types.ID | EditorSettings] = MappingProxyType({}),
        /,
        *,
        after: bpy.types.Node | None = None,
        location: tuple[float, float] = (0.0, 0.0),
        gap: float = 80.0,
        versioned: bool = False,
        scope: ExitStack | None = None,
    ) -> Outcome[bpy.types.Node]:
        """Adds a node of the definition to a tree, its own tree installed in the same edit.

        Args:
            tree: Tree that takes the node.
            namespace: Name the definition's tree is stored under.
            values: Input values by key, a curve or ramp among them.
            after: Node to place it beside.
            location: Canvas position without one.
            gap: Space between the two nodes.
            versioned: Whether the node keeps the definition it is given for good.
            scope: Removes the node, and a tree made for it, when it unwinds.

        Returns:
            The node, linked to nothing.
        """

        def placed(definition: bpy.types.NodeTree, resources: ExitStack, /) -> Outcome[bpy.types.Node]:
            def filled(node: bpy.types.Node, /) -> Outcome[bpy.types.Node]:
                node.width = definition.default_group_node_width
                beside = location if after is None else (after.location_absolute.x + after.width + gap, after.location_absolute.y)
                return LOCATION.write(node, beside).bind(lambda _: KeyedTree.of(definition, namespace).write(node, values)).map(lambda _: node)

            return new_group_node(tree, definition, scope=resources).bind(filled)

        return self.install(namespace, use=placed, versioned=versioned, scope=scope)

    def place(self, node: bpy.types.Node, namespace: str, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Gives a live group node the definition, leaving one a person attached."""
        return in_edit(namespace, lambda edit: edit.place(self, node), scope)


class Body[**P](Protocol):
    """Named function that builds the outputs of a group, read by its name and declaring module."""

    __name__: str
    __module__: str

    def __call__(self, *args: P.args, **kwargs: P.kwargs) -> Input | Mapping[Identifier, Input]:
        """Builds the group outputs over its input expressions."""


@dataclass(frozen=True, kw_only=True, eq=False)
class GroupFunction[**P]:
    """Node group `node_group` declares from a function, placed by calling it like the function.

    A parameter given a record, or a tuple of records, is a panel holding a socket for each
    control. The body receives the same record with every control reading its socket, and
    records of other classes, order or fixed values get a definition of their own.
    """

    body: Body[P]
    kind: type[bpy.types.NodeTree]
    key: Identifier
    name: str
    members: Mapping[str, Value]
    __signature__: inspect.Signature
    definitions: dict[str, NodeGroup] = field(default_factory=dict, init=False, repr=False)
    """Definitions lowered so far, one under an empty name and one for every hash of values that build another graph."""

    @property
    def group(self) -> NodeGroup:
        """Definition over the parameters' defaults."""
        return self._defined(self.parameters)

    @cached_property
    def parameters(self) -> tuple[Part, ...]:
        """Parameters at their defaults, an input socket for each that takes an expression or holds a value."""
        hints = get_type_hints(self.body, include_extras=True)

        def declared(held: inspect.Parameter, /) -> Part:
            hint, default = hints.get(held.name, float), None if held.default is inspect.Parameter.empty else held.default
            part = Part.of(held.name, default, hint)
            linked = part.socket is None and takes_expression(hint)
            return msgspec.structs.replace(part, socket=Socket(key=held.name, kind=bpy.types.NodeSocketFloat, default_value=default)) if linked else part

        return tuple(map(declared, self.__signature__.parameters.values()))

    def __call__(self, *args: P.args, **kwargs: P.kwargs) -> Expr:
        """Places the group node over arguments bound like the body, read at its first output."""
        return self._placed(None, self.__signature__.bind(*args, **kwargs).arguments)

    def output(self, key: Identifier, /, *args: P.args, **kwargs: P.kwargs) -> Expr:
        """Places the group node over arguments bound like the body, read at the output of `key`."""
        return self._placed(key, self.__signature__.bind(*args, **kwargs).arguments)

    def _placed(self, key: Identifier | None, arguments: Mapping[str, object], /) -> Expr:
        given = {part.name: msgspec.structs.replace(part, value=arguments[part.name]) for part in self.parameters if part.name in arguments}
        fixed = (part for part in self.parameters if part.name in given and (part.socket is None or isinstance(given[part.name].value, NodeContent)))
        forms = {part.name: form for part in fixed if (form := shaped(given[part.name])) != shaped(part)}
        variant = f"_{digest(GroupFunction, forms).hex()[:16]}" if forms else ""
        group = self._defined(tuple(given[part.name] if part.name in forms else part for part in self.parameters), variant)
        inputs = {name: operand(control) for part in given.values() for name, control in part.controls() if control.value is not None and not isinstance(control.value, NodeContent)}
        return group.node(inputs, next(group.interface.socket_items("OUTPUT")).key if key is None else key)

    def _defined(self, parameters: tuple[Part, ...], variant: str = "", /) -> NodeGroup:
        """Lowers the body over parameters, once for each variant."""

        def mapped(result: Input | Mapping[Identifier, Input]) -> TypeIs[Mapping[Identifier, Input]]:
            return isinstance(result, Mapping)

        if variant in self.definitions:
            return self.definitions[variant]
        entered = shown(parameters)
        read = {socket.key: group_input(socket) for socket in entered.input_sockets()}
        given = inspect.BoundArguments(self.__signature__, {part.name: part.replaced(read) for part in parameters})
        result = self.body(*given.args, **given.kwargs)
        outputs = result if mapped(result) else {RESULT: result}
        hint = None if outputs is result else get_type_hints(self.body, include_extras=True).get("return")

        def exposed(item: Identifier, term: Input) -> Socket:
            shape = socket_type_of(term)
            port = Socket.of(item, shape if hint is None else hint).default_with(lambda: Socket(key=item, kind=shape))
            return msgspec.structs.replace(port, structure_type=term.structure_type) if isinstance(term, Expr) and term.structure_type != "AUTO" else port

        interface = msgspec.structs.replace(entered, outputs=tuple(starmap(exposed, outputs.items())))
        match NodeGroup.of(f"{self.key}{variant}", interface, outputs, self.kind, name=self.name, members=self.members):
            case Ok(group):
                return self.definitions.setdefault(variant, group)
            case Error(faults):
                raise LookupError(self.key, faults)


# --- [OPERATIONS] -----------------------------------------------------------------------


def group_input(key: Identifier | Socket, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat, *, structure_type: StructureType = "AUTO") -> Expr:
    """Reads a Group Input output by its declaration or interface item key."""
    item, shape, structure = (key.key, key.refined, key.structure_type or "AUTO") if isinstance(key, Socket) else (key, socket_type, structure_type)
    return Expr(kind=bpy.types.NodeGroupInput, socket=item, socket_type=shape, structure_type=structure, key=INPUTS)


def shaped(part: Part, /) -> object:
    """What of a part shapes the graph: a value no socket holds, and the content or absence of one no placement can pass."""
    match part.value:
        case NodeContent() as content:
            return part.name, content.digest_form
        case value if part.socket is not None:
            return part.name, value is None
        case Expr():
            raise TypeError(f"{part.name} takes an expression and states no socket class")
        case msgspec.Struct() | tuple() as held if not isinstance(held, IdName):
            return part.name, type(held).__qualname__, tuple(map(shaped, parts(held, part.annotation)))
        case FunctionType(__module__=module, __qualname__=title) as function if resolve_name(f"{module}:{title}") is function:
            return part.name, title
        case Enum(name=name) as member:
            return part.name, type(member).__qualname__, name
        case value:
            return part.name, value


def operand(control: Part, /) -> Input:
    """Input a placement gives a control's socket."""

    def literal(value: object) -> TypeIs[Value]:
        return all(isinstance(lane, bool | int | float | str | IdName) for lane in (value if isinstance(value, tuple) else (value,)))

    match control.value:
        case Enum() as choice:
            return MenuItem.of(choice).name
        case Expr() as term:
            return term
        case value if literal(value):
            return value
        case value:
            raise TypeError(f"{control.name} takes a value or an expression, not {value!r}")


def node_group[**P](
    kind: type[bpy.types.NodeTree], /, *, key: Identifier | None = None, name: str | None = None, members: Mapping[str, Value] = MappingProxyType({})
) -> Callable[[Body[P]], GroupFunction[P]]:
    """Declares a node group from a function, each record among its parameters a panel."""

    def group(body: Body[P]) -> GroupFunction[P]:
        title = body.__name__.lstrip("_")
        own = item_key(body.__module__.rpartition(".")[2].lstrip("_"), title) if key is None else key
        return GroupFunction(body=body, kind=kind, key=own, name=name or bpy.path.display_name(key or title), members=members, __signature__=inspect.signature(body))

    return group


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["GroupFunction", "NodeGroup", "group_input", "node_group"]
