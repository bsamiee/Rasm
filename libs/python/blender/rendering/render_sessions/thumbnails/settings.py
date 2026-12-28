"""Preferences and editor scope for Geometry Nodes thumbnails."""

from enum import auto, Enum
import math
from typing import Annotated, Final

import bpy
from expression import Some
import msgspec
from rasm.editors.drawing.rectangles import Rect
from rasm.editors.resources.theme import Metrics, Spacing

from rasm.datablocks.rna.conditions import Setting
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import case_choices, choices, enum_choices
from rasm.editors.elements.preferences import Preference
from rasm.editors.screens.areas import AreaQuery
from rasm.render_sessions.previews.lighting import Ambient, PreviewLighting, Studio
from rasm.render_sessions.previews.rig import PreviewMesh
from rasm.render_sessions.thumbnails.targets import PreviewScope

# --- [VALUES] ---------------------------------------------------------------------------

SURFACES: Final = choices(item for item in Descriptor.of(bpy.types.Material, ("preview_render_type",), bpy.types.EnumProperty).prop.enum_items if item.identifier in PreviewMesh.__members__)
DEFAULT_LIGHTING: Final = PreviewLighting()
NODE_EDITOR: Final = Setting(descriptor=Descriptor.of(bpy.types.SpaceNodeEditor, ("tree_type",), bpy.types.EnumProperty), accepted=(bpy.types.GeometryNodeTree.__name__,))
NODE_EDITORS: Final = AreaQuery(space=bpy.types.SpaceNodeEditor, shows=Some(NODE_EDITOR))

# --- [TYPES] ----------------------------------------------------------------------------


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
    scope: Annotated[str, bpy.props.EnumProperty(name="Scope", description="Nodes that take a thumbnail", items=enum_choices(PreviewScope))]
    every: Annotated[bool, bpy.props.BoolProperty(name="All Linked Outputs", description="Every linked output side by side")]
    frames: Annotated[bool, bpy.props.BoolProperty(name="Follow Frame", description="Render again on frame change and during playback")]
    fields: Annotated[bool, bpy.props.BoolProperty(name="Field Nodes", description="Shader nodes of geometry trees as swatches", default=True)]
    surface: Annotated[str, bpy.props.EnumProperty(name="Surface", description="Shader preview surface", items=SURFACES, default=DEFAULT_LIGHTING.surface.name)]
    ambient: Annotated[str, bpy.props.EnumProperty(name="Ambient", description="Shader preview ambient light", items=case_choices(Ambient), default=Studio.__name__)]
    world: Annotated[str, bpy.props.StringProperty(name="World", description="Studio light environment", default=Studio().name)]
    strength: Annotated[float, bpy.props.FloatProperty(name="World Light", description="Ambient light strength", min=0.0, max=10.0, default=DEFAULT_LIGHTING.strength)]
    key: Annotated[float, bpy.props.FloatProperty(name="Key Light", description="Key sun strength", min=0.0, max=20.0, default=DEFAULT_LIGHTING.key)]
    scale: Annotated[float, bpy.props.FloatProperty(name="Thumbnail Size", description="Share of node width", subtype="FACTOR", min=0.25, max=3.0, default=1.0)]
    position: Annotated[str, bpy.props.EnumProperty(name="Position", description="Node side holding thumbnail", items=enum_choices(Position))]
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
        ambient = msgspec.convert({"kind": self.ambient, "name": self.world}, Ambient.__value__)
        return PreviewLighting(surface=PreviewMesh[self.surface], ambient=ambient, strength=self.strength, key=self.key)


NODE_PREVIEWS: Final = Preference(key="node_previews", form=NodePreviews)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
