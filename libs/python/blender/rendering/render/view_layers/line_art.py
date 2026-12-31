"""Edges of a scene drawn by Grease Pencil Line Art, with a pen for each kind of edge."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from types import MappingProxyType
from typing import Annotated, Final, Self, TYPE_CHECKING

import bpy
from expression import Ok, Option
import msgspec
import numpy

from rasm.datablocks.animation import animate, Animation, Driver
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id, remove_ids
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.objects import ObjectState
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import StackEntry, write
from rasm.nodes.expressions.conditions import compare, switch
from rasm.nodes.expressions.values import combine_transform, Expr, Input, invert_matrix, separate_matrix
from rasm.nodes.geometry.fields import named_attribute, POSITION, self_object_transform
from rasm.nodes.groups.definitions import node_group
from rasm.nodes.trees.keys import KeyedTree
from rasm.records.faults import accumulated, combined, Outcome, typed
from rasm.records.fields import Name
from rasm.records.hashes import content_hash
from rasm.records.transactions import commit

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

KINDS: Final = ("use_contour", "use_crease", "use_intersection", "use_material", "use_edge_mark", "use_loose", "use_light_contour", "use_shadow")

MEMBERS: Final = Descriptor.saved(
    bpy.types.GreasePencilLineartModifier,
    lambda prop: (
        prop.identifier not in bpy.types.Modifier.bl_rna.properties
        and prop.identifier not in {*KINDS, "radius", "level_start", "level_end", "use_multiple_levels", "target_layer", "target_material", "use_cache", "is_baked"}
    ),
)

SCENE: Final[Mapping[str, Value]] = MappingProxyType({"source_type": "SCENE"})
DRAWINGS: Final = Ownership(kind=bpy.types.Object, key="line_art", persistence=Persistence.USED)
INKS: Final = Ownership(kind=bpy.types.Material, key="line_art_ink", persistence=Persistence.USED)

PAGE: Final = Driver(
    values={"type": "SCRIPTED", "expression": "pixels * unit / density"},
    variables=tuple(
        {"name": name, "type": "CONTEXT_PROP", "targets[0].context_property": "ACTIVE_SCENE", "targets[0].data_path": path}
        for name, path in (("pixels", "render.resolution_x"), ("unit", "render.ppm_base"), ("density", "render.ppm_factor"))
    ),
)

# --- [TYPES] ----------------------------------------------------------------------------


class Pen(msgspec.Struct, frozen=True, kw_only=True):
    """Pen that draws some kinds of edge.

    Attributes:
        name: Grease Pencil layer its lines are on.
        kinds: Blender's switches of the kinds of edge it draws, such as `use_contour`. An edge of several kinds counts as the first of marked edge, contour, crease, material border and loose edge.
        width: Width of its lines on the page in meters. The pixel density of the scene says how large the page is.
        color: Scene-linear color and opacity.
        hidden: Fewest and most surfaces in front of its lines, both 0 for lines in plain view.
        dash: Length of a dash and of the gap after it on the page in meters, `None` for an unbroken line.
        values: Other members of its Line Art modifier by data path. Blender finds the lines once for all pens, by the first pen's crease angle, camera, light and chaining.
    """

    name: Name
    kinds: frozenset[str]
    width: float = 0.00025
    color: tuple[float, float, float, float] = (0.0, 0.0, 0.0, 1.0)
    hidden: tuple[int, int] = (0, 0)
    dash: tuple[float, float] | None = None
    values: Mapping[str, Value] = msgspec.field(default_factory=dict)

    @classmethod
    def read(cls, modifier: bpy.types.GreasePencilLineartModifier, drawing: bpy.types.Object, namespace: str, /) -> Outcome[Self]:
        """Reads a pen from its Line Art modifier and those that place and break its lines."""
        ink = modifier.target_material
        style = None if ink is None else ink.grease_pencil
        most = modifier.level_end if modifier.use_multiple_levels else modifier.level_start
        held = cls(
            name=modifier.name,
            kinds=frozenset(kind for kind in KINDS if getattr(modifier, kind)),
            width=_decimal(modifier.radius),
            color=(0.0, 0.0, 0.0, 1.0) if style is None else (_decimal(style.color[0]), _decimal(style.color[1]), _decimal(style.color[2]), _decimal(style.color[3])),
            hidden=(modifier.level_start, most),
            values={member.path: _decimal(value) if isinstance(value, float) else value for member in MEMBERS if (value := member.read(modifier)) != SCENE.get(member.path, _default(member.prop))},
        )

        def dashed(step: object, broken: bpy.types.GreasePencilDashModifierSegment) -> Self:
            apart = _decimal(step) if isinstance(step, float) else 0.0
            return msgspec.structs.replace(held, dash=(apart * (broken.dash - 1), apart * (broken.gap + 1))) if apart else held

        match drawing.modifiers.get(held.placed), drawing.modifiers.get(held.dashes):
            case bpy.types.NodesModifier(node_group=bpy.types.NodeTree() as tree) as placed, bpy.types.GreasePencilDashModifierData(segments=segments) if len(segments):
                return KeyedTree.of(tree, namespace).value(placed, "step").map(lambda step: dashed(step, segments[0]))
            case _:
                return Ok(held)

    @property
    def step(self) -> float:
        """Distance between the points of a dashed line on the page, 0 for an unbroken one."""
        return 0.0 if self.dash is None else min(self.dash) / 2.0

    @property
    def placed(self) -> str:
        """Name of the modifier that gives its lines their width on the page."""
        return f"{self.name} Width"

    @property
    def dashes(self) -> str:
        """Name of the modifier that breaks its lines into dashes."""
        return f"{self.name} Dashes"

    def modifiers(self, ink: bpy.types.Material, tree: bpy.types.NodeTree, /, *, first: bool) -> dict[str, StackEntry["rna_enums.ObjectModifierTypeItems"]]:
        """Returns the modifiers that draw its lines, by name."""
        fewest, most = self.hidden
        lines: dict[str, Value | BpyStruct] = {
            **SCENE,
            **self.values,
            **{kind: kind in self.kinds for kind in KINDS},
            "radius": self.width,
            "use_multiple_levels": True,
            "level_start": fewest,
            "level_end": most,
            "target_layer": self.name,
            "target_material": ink,
            "use_cache": not first,
        }
        drawn: dict[str, StackEntry[rna_enums.ObjectModifierTypeItems]] = {self.name: StackEntry(kind="LINEART", values=lines), self.placed: StackEntry(kind="NODES", values={"node_group": tree})}
        if self.dash is None:
            return drawn
        length, gap = self.dash
        step = self.step
        broken = {"tree_node_filter": self.name, "segments[0].dash": round(length / step) + 1, "segments[0].gap": round(gap / step) - 1}
        return {**drawn, self.dashes: StackEntry(kind="GREASE_PENCIL_DASH", values=broken)}


class LineArt(msgspec.Struct, frozen=True, kw_only=True):
    """Line drawing of a scene, one Grease Pencil object with the pens it is drawn with, the first on top.

    Attributes:
        pens: Pens with names of their own. The standard ones follow a technical drawing: heavy contours, thinner edges inside them, and dashes for what a surface hides.
        in_front: Whether lines show through everything, as they are already cut where a surface hides them. Objects Line Art leaves out cover the lines only where this is off.
    """

    pens: tuple[Pen, ...] = (
        Pen(name="Contours", kinds=frozenset({"use_contour", "use_loose"}), width=0.0005),
        Pen(name="Intersections", kinds=frozenset({"use_intersection"}), width=0.00035),
        Pen(name="Creases", kinds=frozenset({"use_crease", "use_edge_mark"})),
        Pen(name="Material Borders", kinds=frozenset({"use_material"}), width=0.00018),
        Pen(name="Hidden Lines", kinds=frozenset({"use_contour", "use_intersection", "use_crease", "use_edge_mark"}), width=0.00018, hidden=(1, 128), dash=(0.002, 0.001)),
    )
    in_front: bool = True

    @staticmethod
    def drawing(scene: bpy.types.Scene, namespace: str, /) -> Option[bpy.types.Object]:
        """Returns the drawing a namespace holds of a scene."""
        return DRAWINGS.find(namespace, source=scene)

    @classmethod
    def read(cls, drawing: bpy.types.Object, namespace: str, /) -> Outcome[Self]:
        """Reads the pens of a drawing as an artist left them."""
        lines = (modifier for modifier in drawing.modifiers if isinstance(modifier, bpy.types.GreasePencilLineartModifier))
        return accumulated(Pen.read(modifier, drawing, namespace) for modifier in lines).map(lambda pens: cls(pens=pens, in_front=drawing.show_in_front))

    def write(self, scene: bpy.types.Scene, namespace: str, /, *, scope: ExitStack | None = None) -> Outcome[bpy.types.Object]:
        """Draws a scene with these pens, in the drawing the namespace holds of it or a new one in the scene's own collection.

        The width of every line stays what the pen states at any distance, resolution and lens. A fault or the scope takes a new drawing away again.

        Returns:
            The drawing, or the fault of the first pen Blender refused.
        """
        with ExitStack() as rollback:

            def built() -> Outcome[bpy.types.Object]:
                name = "Line Art"

                def linked(strokes: bpy.types.GreasePencil) -> Outcome[bpy.types.Object]:
                    made = bpy_call(scene, bpy.data.objects.new, name, strokes)
                    return build_id(made, lambda drawing: bpy_call(scene, scene.collection.objects.link, drawing).map(lambda _: drawing))

                return build_id(bpy_call(scene, bpy.data.grease_pencils.new, name), linked, rollback)

            def penned(drawing: bpy.types.Object, strokes: bpy.types.GreasePencil, tree: bpy.types.NodeTree, inks: tuple[bpy.types.Material, ...]) -> Outcome[bpy.types.Object]:
                keyed, stale = KeyedTree.of(tree, namespace), {modifier.target_layer for modifier in drawing.modifiers if isinstance(modifier, bpy.types.GreasePencilLineartModifier)}

                def layered() -> None:
                    for name in stale.difference(pen.name for pen in self.pens).intersection(strokes.layers.keys()):
                        strokes.layers.remove(strokes.layers[name])
                    for pen in reversed(self.pens):
                        strokes.layers.move_top(strokes.layers.get(pen.name) or strokes.layers.new(pen.name))

                def placed(pen: Pen) -> Outcome[object]:
                    modifier = drawing.modifiers[pen.placed]
                    entered = typed(bpy.types.NodesModifier, pen.placed, modifier).bind(lambda held: keyed.write(held, {"pen": pen.name, "step": pen.step}).bind(lambda _: keyed.bound(held, "page")))
                    return entered.bind(lambda page: animate([(page, Animation(path="value", source=PAGE))]))

                state = ObjectState(
                    values={"show_in_front": self.in_front},
                    material_slots=tuple({"material": ink} for ink in inks),
                    modifiers={name: entry for index, (pen, ink) in enumerate(zip(self.pens, inks, strict=True)) for name, entry in pen.modifiers(ink, tree, first=index == 0).items()},
                )
                spare = tuple(ink for ink, _ in INKS.blocks(namespace, source=scene) if ink not in inks)
                return bpy_call(strokes, layered).bind(lambda _: state.apply(drawing)).bind(lambda _: accumulated(map(placed, self.pens))).bind(lambda _: remove_ids(spare)).map(lambda _: drawing)

            def filled(drawing: bpy.types.Object) -> Outcome[bpy.types.Object]:
                inks = accumulated(INKS.acquire(namespace, partial(_ink, pen), fill=partial(_inked, pen), scope=rollback, source=scene, content=content_hash(Pen, pen.name)) for pen in self.pens)
                return combined(typed(bpy.types.GreasePencil, drawing.name, drawing.data), _on_page.group.install(namespace, scope=rollback), inks).bind(partial(penned, drawing))

            return commit(DRAWINGS.acquire(namespace, built, fill=filled, scope=rollback, source=scene), rollback, scope)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READING]


def _decimal(value: float, /) -> float:
    """Returns the number a person wrote for the single Blender keeps of it."""
    return float(numpy.format_float_positional(numpy.float32(value)))


def _default(prop: bpy.types.Property, /) -> Value:
    match prop:
        case bpy.types.BoolProperty(is_array=True) | bpy.types.IntProperty(is_array=True) | bpy.types.FloatProperty(is_array=True):
            return tuple(prop.default_array)
        case bpy.types.BoolProperty() | bpy.types.IntProperty() | bpy.types.FloatProperty() | bpy.types.EnumProperty() | bpy.types.StringProperty():
            return prop.default
        case _:
            return None


# --- [DRAWING]


def _ink(pen: Pen, /) -> Outcome[bpy.types.Material]:
    made = bpy_call(bpy.data.materials, bpy.data.materials.new, pen.name)
    return build_id(made, lambda ink: bpy_call(ink, bpy.data.materials.create_gpencil_data, ink).map(lambda _: ink))


def _inked(pen: Pen, ink: bpy.types.Material, /) -> Outcome[bpy.types.Material]:
    return write(ink, {"grease_pencil.color": pen.color, "grease_pencil.show_stroke": True, "grease_pencil.show_fill": False}).map(lambda _: ink)


@node_group(bpy.types.GeometryNodeTree, members={"is_modifier": True})
def _on_page(
    strokes: Annotated[Expr, bpy.types.NodeSocketGeometry],
    /,
    *,
    pen: Annotated[Input, bpy.types.NodeSocketString, msgspec.Meta(description="Layer with the lines of the pen")] = "",
    page: Annotated[Input[float], bpy.types.NodeSocketFloatDistance, msgspec.Meta(gt=0.0, description="Width of the page the picture fills")] = 0.4,
    step: Annotated[Input[float], bpy.types.NodeSocketFloatDistance, msgspec.Meta(ge=0.0, description="Distance on the page between the points of a dashed line, 0 for an unbroken one")] = 0.0,
) -> Annotated[Expr, bpy.types.NodeSocketGeometry]:
    """Gives the lines of a pen the width they have on the page, whatever their distance from the camera."""
    camera = Expr.of(bpy.types.GeometryNodeInputActiveCamera, socket="Active Camera", socket_type=bpy.types.NodeSocketObject)
    lens = Expr(kind=bpy.types.GeometryNodeCameraInfo, inputs=(("Camera", camera),), socket="Projection Matrix", socket_type=bpy.types.NodeSocketMatrix)
    stand = Expr.of(bpy.types.GeometryNodeObjectInfo, camera)
    view = invert_matrix(combine_transform(translation=stand.at("Location", bpy.types.NodeSocketVector), rotation=stand.at("Rotation", bpy.types.NodeSocketRotation)))
    ahead = -(view @ (self_object_transform() @ POSITION))["Z"]
    size = switch(lens.at("Is Orthographic", bpy.types.NodeSocketBool), ahead, 1.0) * 2.0 / (separate_matrix(lens, 1, 1) * page)
    chosen = Expr.of(bpy.types.GeometryNodeInputNamedLayerSelection, pen, socket="Selection", socket_type=bpy.types.NodeSocketBool)
    broken = chosen & compare("GREATER_THAN", step, 0.0, data_type=bpy.types.NodeSocketFloat)
    even = (("Curve", strokes), ("Selection", broken), ("Mode", "Length"), ("Length", step * size))
    points = Expr(kind=bpy.types.GeometryNodeResampleCurve, inputs=even, socket="Curve", socket_type=bpy.types.NodeSocketGeometry)
    widened = (("Curve", points), ("Selection", chosen), ("Radius", named_attribute("radius", bpy.types.NodeSocketFloat) * size))
    return Expr(kind=bpy.types.GeometryNodeSetCurveRadius, inputs=widened, socket="Curve", socket_type=bpy.types.NodeSocketGeometry)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LineArt", "Pen"]
