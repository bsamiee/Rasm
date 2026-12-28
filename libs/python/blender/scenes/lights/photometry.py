"""Placed lamps written onto Blender lights: kind, size, watts, color, exposure and the beam of a fixture."""

from contextlib import ExitStack
import math
from typing import Final, TYPE_CHECKING

import bpy
from expression import Ok
from mathutils import Matrix

from rasm.datablocks.rna.definitions import redeclared
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.lighting_design.rigs.emitters import Area, Light, Point, Spot, Sun
from rasm.lighting_design.rigs.placement import PlacedLight
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.groups.graphs import Graph
from rasm.nodes.trees.editing import tree_of
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import Outcome

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

LIGHT_TYPE: Final = Descriptor.of(bpy.types.Light, "type", bpy.types.EnumProperty)
TEMPERATURE: Final = redeclared(Descriptor.of(bpy.types.Light, "temperature", bpy.types.FloatProperty).prop)

# --- [OPERATIONS] -----------------------------------------------------------------------


def write_light(light: bpy.types.Light, placement: PlacedLight, namespace: str, /, *, scope: ExitStack | None = None) -> Outcome[None]:
    """Makes a Blender light the placed lamp, whatever kind it was, its stops as the light's exposure.

    Args:
        light: Light to write.
        placement: Lamp with its meters from the target and the light it brings there.
        namespace: Name the nodes that shape its beam are stored under.
        scope: Takes the node changes back when it closes.

    Returns:
        Nothing, or what Blender refused.
    """

    def set_power(power: float) -> Outcome[None]:
        kind, values = light_values(placement, power)
        return (
            LIGHT_TYPE
            .write(light, kind)
            .bind(lambda _: write(light.type_recast(), values))
            .bind(lambda _: write(light.type_recast(), {} if placement.light.normalize else {"energy": power / light.area(matrix_world=Matrix.Identity(4))}))
            .bind(lambda _: shape_beam(light, placement.light, namespace, scope=scope))
        )

    return placement.power.bind(set_power)


def light_values(placement: PlacedLight, power: float, /) -> tuple["rna_enums.LightTypeItems", dict[str, Value]]:
    light, width = placement.light, placement.width
    temperature: dict[str, Value] = {"temperature": light.temperature} if light.temperature is not None else {}
    shared: dict[str, Value] = {"energy": power, "exposure": light.stops, "normalize": light.normalize, "color": light.color, "use_temperature": light.temperature is not None, **temperature}
    bulb: dict[str, Value] = {"shadow_soft_size": width / 2.0, "use_soft_falloff": True}
    match light.emitter:
        case Point():
            return "POINT", {**bulb, **shared}
        case Spot(beam=beam, blend=blend):
            return "SPOT", {**bulb, "spot_size": beam, "spot_blend": blend, **shared}
        case Area(shape=shape, aspect=aspect, spread=spread):
            return "AREA", {"shape": shape, "size": width, "size_y": width / aspect, "spread": spread, **shared}
        case Sun():
            return "SUN", {"angle": light.size, **shared}


def shape_beam(data: bpy.types.Light, light: Light, namespace: str, /, *, scope: ExitStack | None = None) -> Outcome[None]:
    """Gives a Blender light the beam of a fixture's IES file and the uneven face of a panel, which Cycles renders, or an even one again. Nodes someone else made stay as they are."""
    face = light.emitter if isinstance(light.emitter, Area) and (light.emitter.edge, light.emitter.fade) != (1.0, 1.0) else None
    profile = light.ies_profile
    beam: Input = Expr(kind=bpy.types.ShaderNodeTexIES, inputs=(("Strength", 1.0),), members={"mode": "EXTERNAL", "filepath": profile}, socket="Fac") if profile is not None else 1.0
    emission = Expr(kind=bpy.types.ShaderNodeEmission, inputs=(("Color", (1.0, 1.0, 1.0, 1.0)), ("Strength", beam if face is None else face_strength(face) * beam)), socket="Emission")
    output = Expr(kind=bpy.types.ShaderNodeOutputLight, inputs=(("Surface", emission),), members={"is_active_output": True})

    def reconcile(tree: bpy.types.ShaderNodeTree) -> Outcome[None]:
        return (
            Graph.of(bpy.types.ShaderNodeTree, output).bind(lambda graph: reconcile_tree(graph, tree, namespace, scope=scope)).map(lambda _: None)
            if profile is not None or face is not None or KeyedTree.of(tree, namespace).nodes
            else Ok(None)
        )

    return tree_of(data).bind(reconcile)


def face_strength(panel: Area, /) -> Expr:
    """Returns the light at each place of a panel over its mean."""
    place = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Parametric", socket_type=bpy.types.NodeSocketVector)
    x, y = (2.0 * place[axis] - 1.0 for axis in ("X", "Y"))
    rim = x * x + y * y - (0.5 * (x * y) ** 2.0 if panel.shape == "RECTANGLE" else 0.0)
    along = place["Y"] if panel.aspect <= 1.0 else place["X"]
    return 2.0 ** (rim * math.log2(panel.edge) + along * math.log2(panel.fade) - math.log2(panel.mean))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["write_light"]
