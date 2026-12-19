"""Geometry node preview targets and their paths through nested groups."""

from enum import auto, Enum
from functools import partial, reduce
import itertools
from typing import Annotated, Final, Protocol, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
import msgspec
import networkx

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ...data.ids.references import Handle
from ...data.lifecycle.identity import Identity
from ...data.rna.paths import struct_at
from ...nodes.trees import endpoints, group_tree
from ...settings.attachments import Attachment

# --- [TYPES] ----------------------------------------------------------------------------


class PreviewScope(Enum):
    """Nodes that take a thumbnail."""

    ALL = auto()
    SELECTED = auto()
    MARKED = auto()


class RenderKind(Enum):
    """Isolated render a node output takes."""

    FIELD_SWATCH = auto()
    GEOMETRY_CLAY = auto()


class TargetFilter(Protocol):
    """Settings protocol controlling which geometry node outputs produce preview targets."""

    scope: str
    every: bool
    fields: bool


# --- [CONSTANTS] ------------------------------------------------------------------------

VALUED_SOCKETS: Final = frozenset({"VALUE", "INT", "BOOLEAN"})

# --- [MODELS] ---------------------------------------------------------------------------


class NodeSetting(bpy.types.PropertyGroup):
    """Node thumbnail settings."""

    use_output: Annotated[bool, bpy.props.BoolProperty(name="Pick Output", description="Show the named output, first linked when off")]
    output: Annotated[str, bpy.props.StringProperty(name="Output", description="Name of the shown output")]


class Editor(msgspec.Struct, frozen=True, kw_only=True):
    """Source scene, object, modifier, and group path one geometry node editor previews."""

    item: Handle[bpy.types.Object]
    scene: Handle[bpy.types.Scene]
    modifier: str
    groups: tuple[str, ...]

    @classmethod
    def of(cls, space: bpy.types.SpaceNodeEditor, scene: bpy.types.Scene) -> Outcome[Option[Self]]:
        """Reads a unique native group path and its active or sole modifier, refusing ambiguous editor paths."""
        match space.id_from, space.node_tree:
            case bpy.types.Object() as item, bpy.types.GeometryNodeTree() as root:
                using = tuple(modifier for modifier in item.modifiers if isinstance(modifier, bpy.types.NodesModifier) and modifier.node_group == root)
                match item.modifiers.active, using:
                    case bpy.types.NodesModifier(node_group=group) as modifier, _ if group == root:
                        chosen = Some(modifier)
                    case _, (modifier,):
                        chosen = Some(modifier)
                    case _, ():
                        return Ok(NOTHING)
                    case _:
                        return Error(Fault.of(Reason.UNMET, space, tuple(modifier.name for modifier in using), member="explicit preview modifier"))
                return enclosing(space).map(
                    lambda groups: chosen.map(lambda modifier: cls(item=Handle.of(item), scene=Handle.of(scene), modifier=modifier.name, groups=tuple(node.name for node in groups)))
                )
            case _:
                return Ok(NOTHING)

    def tree(self, root: bpy.types.NodeTree) -> Option[bpy.types.NodeTree]:
        """Returns tree group path reaches from root."""
        return reduce(lambda held, name: held.bind(lambda tree: option.of_optional(tree.nodes.get(name))).bind(group_tree), self.groups, Some(root))

    def held(self) -> Outcome[bpy.types.NodeTree]:
        """Resolves the group of the editor's modifier."""
        return self.item.resolve().bind(
            lambda item: (
                option
                .of_optional(try_downcast(bpy.types.NodesModifier, item.modifiers.get(self.modifier)))
                .bind(lambda found: option.of_optional(found.node_group))
                .to_result_with(partial(Fault.of, Reason.ABSENT, item.modifiers, member=self.modifier))
            )
        )


class PreviewTarget(msgspec.Struct, frozen=True, kw_only=True):
    """Node output a job renders and a cell draws, with the isolated render it takes and whether a uniform value reads back."""

    editor: Editor
    node: str
    socket: str
    kind: RenderKind
    valued: bool


# --- [OPERATIONS] -----------------------------------------------------------------------


def targets(identity: Identity, editor: Editor, tree: bpy.types.NodeTree, settings: TargetFilter) -> Outcome[tuple[tuple[bpy.types.Node, bpy.types.NodeSocket, PreviewTarget], ...]]:
    """Returns in-scope tree nodes outside zones with the targets their outputs and setting choose."""
    scope = PreviewScope[settings.scope]
    following: networkx.DiGraph[str, dict[str, object], dict[str, object]] = networkx.DiGraph(
        (source.name, sink.name) for link in tree.links if link.is_valid and not link.is_muted for source, _, sink, _ in (endpoints(link),)
    )
    following.add_nodes_from(node.name for node in tree.nodes)

    def within(start: bpy.types.Node, end: bpy.types.Node) -> set[str]:
        boundary = end.name
        return {start.name} | networkx.descendants(networkx.subgraph_view(following, filter_edge=lambda source, _: source != boundary), start.name)

    zones = set().union(*(within(start, end) for start in tree.nodes for end in struct_at(start, ("paired_output",), bpy.types.Node).to_list()))

    def chosen(node: bpy.types.Node, setting: NodeSetting) -> tuple[bpy.types.NodeSocket, ...]:
        eligible = (
            tuple(
                socket
                for socket in node.outputs
                if socket.enabled and not socket.hide and (socket.type == "GEOMETRY" or (isinstance(node, bpy.types.ShaderNode) and socket.type in {"RGBA", "VECTOR", "VALUE"}))
            )
            if isinstance(node.id_data, bpy.types.GeometryNodeTree)
            else ()
        )
        used_sockets = tuple(socket for socket in eligible if socket.is_linked)
        picked = tuple(socket for socket in eligible if setting.use_output and socket.name == setting.output)
        return used_sockets if settings.every else (picked or used_sockets or eligible)[:1]

    def shown(node: bpy.types.Node) -> bool:
        match scope:
            case PreviewScope.ALL:
                return True
            case PreviewScope.SELECTED:
                return node.select
            case PreviewScope.MARKED:
                return node.show_preview

    def isolated(node: bpy.types.Node, socket: bpy.types.NodeSocket) -> Option[PreviewTarget]:
        kind = Some(RenderKind.GEOMETRY_CLAY) if socket.type == "GEOMETRY" else Some(RenderKind.FIELD_SWATCH) if settings.fields and isinstance(node, bpy.types.ShaderNode) else NOTHING
        return kind.map(lambda found: PreviewTarget(editor=editor, node=node.name, socket=socket.identifier, kind=found, valued=socket.type in VALUED_SOCKETS))

    candidates = tuple(
        node for node in tree.nodes if not (isinstance(node, bpy.types.NodeFrame | bpy.types.NodeReroute | bpy.types.NodeGroupInput | bpy.types.NodeGroupOutput) or node.mute or node.name in zones)
    )
    return SETTING.bound(identity).map(
        lambda attached: tuple((node, socket, target) for node in candidates if shown(node) for socket in chosen(node, attached.struct(node)) for target in isolated(node, socket).to_list())
    )


def enclosing(space: bpy.types.SpaceNodeEditor) -> Outcome[tuple[bpy.types.Node, ...]]:
    """Resolves unique group instances between native adjacent trees; repeated instances require an explicit `Editor.groups` path."""
    trees = tuple(item.node_tree for item in space.path)

    def entered(parent: bpy.types.NodeTree | None, child: bpy.types.NodeTree | None) -> Outcome[bpy.types.Node]:
        match parent, child:
            case bpy.types.NodeTree(), bpy.types.NodeTree():
                match tuple(node for node in parent.nodes if group_tree(node) == Some(child)):
                    case (node,):
                        return Ok(node)
                    case matches:
                        return Error(Fault.of(Reason.OUTSIDE, space, tuple(node.name for node in matches), member="explicit Editor.groups for an ambiguous native path"))
            case _:
                return Error(Fault.of(Reason.ABSENT, space, member="native node-tree path"))

    return accumulated(itertools.starmap(entered, itertools.pairwise(trees)))


# --- [COMPOSITION] ----------------------------------------------------------------------

SETTING: Final = Attachment(key="node_preview", form=NodeSetting, owner=bpy.types.Node)
# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SETTING", "Editor", "PreviewScope", "PreviewTarget", "RenderKind", "enclosing", "targets"]
