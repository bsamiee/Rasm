"""Geometry nodes a thumbnail can show, their paths through nested groups, and the preferences that choose among them."""

from collections.abc import Mapping
from enum import auto, Enum
from functools import partial, reduce
import itertools
import math
from typing import Annotated, Final, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.rectangles import Rect
from rasm.addons.screens.areas import AreaQuery, EditorArea
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.preferences import Preference
from rasm.addons.theme import Metrics, Spacing
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.conditions import Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import struct_at
from rasm.nodes.trees.editing import group_tree
from rasm.nodes.trees.traversal import successors
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.iterables import grouped, reachable
from rasm.render.previews.studio import PreviewLighting, PreviewMesh

# --- [VALUES] ---------------------------------------------------------------------------

VALUED_SOCKETS: Final = frozenset({"VALUE", "INT", "BOOLEAN"})

SURFACES: Final = enum_items(item for item in Descriptor.of(bpy.types.Material, "preview_render_type", bpy.types.EnumProperty).prop.enum_items if item.identifier in PreviewMesh.__members__)
DEFAULT_LIGHTING: Final = PreviewLighting()
NODE_EDITOR: Final = Equals(descriptor=Descriptor.of(bpy.types.SpaceNodeEditor, "tree_type", bpy.types.EnumProperty), accepted=(bpy.types.GeometryNodeTree.__name__,))
NODE_EDITORS: Final = AreaQuery(space=bpy.types.SpaceNodeEditor, shows=NODE_EDITOR)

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


class NodeSetting(bpy.types.PropertyGroup):
    """Node thumbnail settings."""

    use_output: Annotated[bool, bpy.props.BoolProperty(name="Pick Output", description="Show the named output, first linked when off")]
    output: Annotated[str, bpy.props.StringProperty(name="Output", description="Name of the shown output")]


SETTING: Final = Attachment(key="node_preview", form=NodeSetting, owner=bpy.types.Node)


class Editor(msgspec.Struct, frozen=True, kw_only=True):
    """Source scene, object, modifier, and group path one geometry node editor previews."""

    item: IdReference[bpy.types.Object]
    scene: IdReference[bpy.types.Scene]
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
                    lambda groups: chosen.map(lambda modifier: cls(item=IdReference.of(item), scene=IdReference.of(scene), modifier=modifier.name, groups=tuple(node.name for node in groups)))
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


class NodeView(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Node tree being edited and the window regions showing it."""

    scene: bpy.types.Scene
    space: bpy.types.SpaceNodeEditor
    tree: bpy.types.NodeTree
    regions: tuple[bpy.types.Region, ...]


class Position(Enum):
    """Side of a node its thumbnails sit on."""

    ABOVE = auto()
    BELOW = auto()
    LEFT = auto()
    RIGHT = auto()


class NodePreviews(bpy.types.PropertyGroup):
    """Node preview settings of extension preferences, the previews rendering under their lighting and drawing by their thumbnail members."""

    enabled: Annotated[bool, bpy.props.BoolProperty(name="Show Previews", description="Thumbnails over node editor nodes", default=True)]
    automatic: Annotated[bool, bpy.props.BoolProperty(name="Auto Update", description="Changed nodes render again", default=True)]
    scope: Annotated[str, bpy.props.EnumProperty(name="Scope", description="Nodes that take a thumbnail", items=enum_items(PreviewScope))]
    every: Annotated[bool, bpy.props.BoolProperty(name="All Linked Outputs", description="Every linked output side by side")]
    frames: Annotated[bool, bpy.props.BoolProperty(name="Follow Frame", description="Render again on frame change and during playback")]
    fields: Annotated[bool, bpy.props.BoolProperty(name="Field Nodes", description="Shader nodes of geometry trees as swatches", default=True)]
    surface: Annotated[str, bpy.props.EnumProperty(name="Surface", description="Shader preview surface", items=SURFACES, default=DEFAULT_LIGHTING.surface.name)]
    world: Annotated[str, bpy.props.StringProperty(name="World", description="World studio light around shader previews, uniform white when empty", default=str(DEFAULT_LIGHTING.ambient))]
    strength: Annotated[float, bpy.props.FloatProperty(name="World Light", description="Ambient light strength", min=0.0, max=10.0, default=DEFAULT_LIGHTING.strength)]
    key: Annotated[float, bpy.props.FloatProperty(name="Key Light", description="Key sun strength", min=0.0, max=20.0, default=DEFAULT_LIGHTING.key)]
    scale: Annotated[float, bpy.props.FloatProperty(name="Thumbnail Size", description="Share of node width", subtype="FACTOR", min=0.25, max=3.0, default=1.0)]
    position: Annotated[str, bpy.props.EnumProperty(name="Position", description="Node side holding thumbnail", items=enum_items(Position))]
    use_enlarge: Annotated[bool, bpy.props.BoolProperty(name="Enlarge Active Node", description="Active node thumbnail larger on top")]
    enlarge: Annotated[float, bpy.props.FloatProperty(name="Enlarge", description="Active node scale while enlarged", min=1.25, max=6.0, default=2.5)]
    checker: Annotated[bool, bpy.props.BoolProperty(name="Checkerboard", description="Theme checker behind thumbnails")]
    show_values: Annotated[bool, bpy.props.BoolProperty(name="Show Values", description="Number on uniform swatches", default=True)]
    limit: Annotated[int, bpy.props.IntProperty(name="Cached Thumbnails", description="Thumbnails kept in GPU memory and on disk", min=16, max=4096, default=256)]

    def placed(self, node: bpy.types.Node, count: int, metrics: Metrics, /) -> tuple[Rect, float]:
        """Places a node's pictures beside it, two to a row, and returns their frame in the editor's view with the side of each picture."""
        tree, columns, gap = node.id_data, min(count, 2), metrics.spaced(Spacing.TEMPLATE)
        grown = self.enlarge if self.use_enlarge and isinstance(tree, bpy.types.NodeTree) and tree.nodes.active == node else 1.0
        side = node.width * metrics.scale * self.scale * grown / columns
        width, height = side * columns, side * math.ceil(count / columns)
        left, top = node.location_absolute[0] * metrics.scale, node.location_absolute[1] * metrics.scale
        match Position[self.position]:
            case Position.ABOVE:
                x, y = left, top + gap
            case Position.BELOW:
                x, y = left, top - node.dimensions[1] - gap - height
            case Position.LEFT:
                x, y = left - gap - width, top - height
            case Position.RIGHT:
                x, y = left + node.dimensions[0] + gap, top - height
        return Rect(x=x, y=y, width=width, height=height), side

    @property
    def lighting(self) -> PreviewLighting:
        """Shader preview lighting."""
        return PreviewLighting(surface=PreviewMesh[self.surface], ambient=self.world or None, strength=self.strength, key=self.key)


NODE_PREVIEWS: Final = Preference("node_previews", NodePreviews)

# --- [OPERATIONS] -----------------------------------------------------------------------


def targets(addon: Addon, editor: Editor, tree: bpy.types.NodeTree, settings: NodePreviews) -> Outcome[tuple[tuple[bpy.types.Node, bpy.types.NodeSocket, PreviewTarget], ...]]:
    """Returns in-scope tree nodes outside zones with the targets their outputs and setting choose."""
    scope = PreviewScope[settings.scope]
    following = successors(tree, accepts=lambda link: link.is_valid and not link.is_muted)
    zones = frozenset(
        node for start in tree.nodes for end in struct_at(start, "paired_output", bpy.types.Node).to_list() for node in reachable((start,), lambda held: () if held == end else following[held])
    )

    def chosen(node: bpy.types.Node, setting: NodeSetting) -> tuple[bpy.types.NodeSocket, ...]:
        eligible = (
            tuple(
                socket
                for socket in node.outputs
                if socket.enabled and not socket.hide and (socket.type == "GEOMETRY" or (isinstance(node, bpy.types.ShaderNode) and socket.type in VALUED_SOCKETS | {"RGBA", "VECTOR"}))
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
        node for node in tree.nodes if not (isinstance(node, bpy.types.NodeFrame | bpy.types.NodeReroute | bpy.types.NodeGroupInput | bpy.types.NodeGroupOutput) or node.mute or node in zones)
    )
    return SETTING.bound(addon).map(
        lambda attached: tuple((node, socket, target) for node in candidates if shown(node) for socket in chosen(node, attached.struct(node)) for target in isolated(node, socket).to_list())
    )


def node_views(addon: Addon, /) -> Mapping[Editor, NodeView]:
    """Finds the previewed node editors on screen, logging one whose modifier or group path is ambiguous."""

    def read(at: EditorArea) -> tuple[tuple[Editor, NodeView], ...]:
        match at.area.spaces.active:
            case bpy.types.SpaceNodeEditor(edit_tree=bpy.types.NodeTree() as tree) as space:
                scene = at.window.scene
                editors = addon.log.to_option(Editor.of(space, scene)).to_list()
                return tuple(
                    (editor, NodeView(scene=scene, space=space, tree=tree, regions=(region,))) for found in editors for editor in found.to_list() for region in at.region_of().to_option().to_list()
                )
            case _:
                return ()

    shown = grouped(itertools.chain.from_iterable(map(read, NODE_EDITORS.areas())))
    return {editor: msgspec.structs.replace(views[0], regions=tuple(region for view in views for region in view.regions)) for editor, views in shown.items()}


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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
