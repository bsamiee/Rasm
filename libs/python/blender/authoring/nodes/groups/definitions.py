"""Group definitions: an interface, a graph and the tree they are installed as."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import partial
from types import MappingProxyType
from typing import overload, override

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec
from rasm.nodes.expressions.conditions import menu_switch
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.groups.graphs import encode, Graph, INPUTS, Node, OUTPUTS
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.interfaces.socket_types import StructureType
from rasm.nodes.settings.contents import Members, NodeContent

from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.nodes.interfaces.sockets import NodeInput, Socket
from rasm.nodes.trees.editing import group_tree
from rasm.nodes.trees.reconciliation import in_edit, Reconciliation
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash

# --- [TYPES] ----------------------------------------------------------------------------


class NodeGroup(NodeContent, frozen=True, kw_only=True):
    """Definition of a node group, shared by every node that uses it or made anew for each."""

    key: Identifier
    name: str
    graph: Graph
    interface: Interface = Interface()
    saved: Persistence = Persistence.USED
    single: bool = True
    reuse_imports: bool = False
    versioned: bool = False

    @staticmethod
    def of(
        key: Identifier, interface: Interface, outputs: Mapping[Identifier, Input], kind: type[bpy.types.NodeTree], /, *, name: str | None = None, members: Members = MappingProxyType({})
    ) -> Outcome["NodeGroup"]:
        """Builds the definition whose outputs are expressions over its inputs, each menu input anchored to its items where no output reads it."""
        entered = {INPUTS: Node(kind=bpy.types.NodeGroupInput)} if interface.inputs or interface.panels else {}
        output = Expr(kind=bpy.types.NodeGroupOutput, inputs=tuple(outputs.items()), members={"is_active_output": True}, key=Some(OUTPUTS))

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

    @property
    def ownership(self) -> Ownership[bpy.types.NodeTree]:
        """Native ownership of the generated definition."""
        return Ownership(kind=self.graph.kind, key=self.key, persistence=self.saved, single=self.single)

    @property
    @override
    def digest_form(self) -> object:
        return (self.key, self.saved, self.single, self.graph.digest_form, self.interface)

    @property
    @override
    def node_form(self) -> object:
        return (self.key, self.graph.kind.__name__, self.single)

    def imported_ownership(self) -> tuple[Ownership[bpy.types.NodeTree], ...]:
        """Returns this definition and descendant ownership rows that opt into import reuse."""
        own = (self.ownership,) if self.reuse_imports else ()
        return tuple(dict.fromkeys((*own, *(row for group in self.graph.contents.values() if isinstance(group, NodeGroup) for row in group.imported_ownership()))))

    def version(self) -> "NodeGroup":
        """The definition under a key that ends in a hash of its content, down to the groups inside it, whose tree no later edit touches."""
        if self.versioned:
            return self

        def kept(node: Node, /) -> Node:
            return msgspec.structs.replace(node, content=node.content.map(lambda content: content.version() if isinstance(content, NodeGroup) else content))

        nodes = MappingProxyType({key: kept(node) for key, node in self.graph.nodes.items()})
        held = msgspec.structs.replace(self, graph=msgspec.structs.replace(self.graph, nodes=nodes), versioned=True)
        return msgspec.structs.replace(held, key=f"{self.key}_{content_hash(NodeGroup, encode(held.digest_form)).hex()[:16]}")

    # --- [NODES]

    @property
    @override
    def outputs(self) -> Mapping[str | int, tuple[type[bpy.types.NodeSocket], StructureType]]:
        ports = enumerate(self.interface.socket_items("OUTPUT"))
        return {address: (port.refined, port.structure_type or "AUTO") for index, port in ports for address in (index, port.key)}

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        return Ok(group_tree(live).bind(lambda tree: self.ownership.tag(namespace, tree)).is_some())

    @override
    def fill(self, live: bpy.types.Node, edit: Reconciliation, /) -> Outcome[bool]:
        return edit.place(self, live)

    def node(self, inputs: Mapping[Identifier, Input], output: Identifier, /) -> Expr:
        """Builds a group node over values by input key, read at one output key."""
        socket = {socket.key: socket for socket in self.interface.socket_items("OUTPUT")}[output]
        return Expr(
            kind=bpy.types.ShaderNodeGroup,
            inputs=tuple(inputs.items()),
            content=Some(self),
            socket=output,
            socket_type=socket.refined,
            structure_type=socket.structure_type or "AUTO",
            region=None if self.single else object(),
        )

    # --- [TREES]

    @overload
    def install(self, namespace: str, /, *, of: Option[bpy.types.ID] = NOTHING, versioned: bool = False, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.NodeTree]: ...
    @overload
    def install[T](
        self, namespace: str, /, *, use: Callable[[bpy.types.NodeTree, ExitStack], Outcome[T]], of: Option[bpy.types.ID] = NOTHING, versioned: bool = False, scope: Option[ExitStack] = NOTHING
    ) -> Outcome[T]: ...
    def install[T](
        self,
        namespace: str,
        /,
        *,
        use: Callable[[bpy.types.NodeTree, ExitStack], Outcome[T]] | None = None,
        of: Option[bpy.types.ID] = NOTHING,
        versioned: bool = False,
        scope: Option[ExitStack] = NOTHING,
    ) -> Outcome[bpy.types.NodeTree | T]:
        """Makes the definition's tree, or brings the one a namespace holds up to date.

        Args:
            namespace: Name the tree is stored under.
            use: Work on the tree in the same edit, whose answer is returned.
            of: Data-block the tree belongs to.
            versioned: Whether a tree in the file stays as it stands and a changed definition gets one of its own beside it, so a saved file keeps what it was made with.
            scope: Undoes the edit when it unwinds.

        Returns:
            The answer of `use`, else the tree.
        """
        group = self.version() if versioned else self

        def installed(edit: Reconciliation, /) -> Outcome[bpy.types.NodeTree | T]:
            made = edit.make(group, of=of)
            return made.map(lambda result: result[0]) if use is None else made.bind(lambda result: use(result[0], edit.resources))

        return in_edit(namespace, installed, scope)

    def place(self, node: bpy.types.Node, namespace: str, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[bool]:
        """Gives a live group node the definition, leaving one a person attached."""
        return in_edit(namespace, lambda edit: edit.place(self, node), scope)


# --- [OPERATIONS] -----------------------------------------------------------------------


def group_input(key: Identifier | Socket, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat, *, structure_type: StructureType = "AUTO") -> Expr:
    """Reads a Group Input output by its declaration or interface item key."""
    item, shape, structure = (key.key, key.refined, key.structure_type or "AUTO") if isinstance(key, Socket) else (key, socket_type, structure_type)
    return Expr(kind=bpy.types.NodeGroupInput, socket=item, socket_type=shape, structure_type=structure, key=Some(INPUTS))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["NodeGroup", "group_input"]
