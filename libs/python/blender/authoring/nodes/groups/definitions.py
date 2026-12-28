"""Group definitions: an interface, a graph and the tree they are installed as."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import partial
from types import MappingProxyType
from typing import overload

import bpy
import msgspec.structs

from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.conditions import menu_switch
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.groups.graphs import Graph, GroupDefinition, INPUTS, Node, OUTPUTS
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.interfaces.socket_types import StructureType
from rasm.nodes.interfaces.sockets import NodeInput, Socket
from rasm.nodes.settings.contents import EditorSettings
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


# --- [OPERATIONS] -----------------------------------------------------------------------


def group_input(key: Identifier | Socket, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat, *, structure_type: StructureType = "AUTO") -> Expr:
    """Reads a Group Input output by its declaration or interface item key."""
    item, shape, structure = (key.key, key.refined, key.structure_type or "AUTO") if isinstance(key, Socket) else (key, socket_type, structure_type)
    return Expr(kind=bpy.types.NodeGroupInput, socket=item, socket_type=shape, structure_type=structure, key=INPUTS)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["NodeGroup", "group_input"]
