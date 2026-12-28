"""Placed lamps written onto Blender lights: kind, size, watts, color, exposure and the beam of a fixture."""

from contextlib import ExitStack
from typing import Final, TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option
from mathutils import Matrix

from rasm.datablocks.rna.definitions import redeclared
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import assigned
from rasm.lighting_design.rigs.emitters import Area, Point, Spot, Sun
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

LIGHT_TYPE: Final = Descriptor.of(bpy.types.Light, ("type",), bpy.types.EnumProperty)
TEMPERATURE: Final = redeclared(Descriptor.of(bpy.types.Light, ("temperature",), bpy.types.FloatProperty).prop)

# --- [OPERATIONS] -----------------------------------------------------------------------


def write_light(light: bpy.types.Light, placement: PlacedLight, namespace: str, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
    """Makes a Blender light the placed lamp, whatever kind it was, its stops as the light's exposure.

    Args:
        light: Light to write.
        placement: Lamp with its meters from the target and the light it brings there.
        namespace: Name the nodes of an IES profile are stored under.
        scope: Takes the node changes back when it closes.

    Returns:
        Nothing, or what Blender refused.
    """

    def write(power: float) -> Outcome[None]:
        kind, values = light_values(placement, power)
        return (
            LIGHT_TYPE
            .write(light, kind)
            .bind(lambda _: assigned(light.type_recast(), values))
            .bind(lambda _: Ok(None) if placement.light.normalize else assigned(light.type_recast(), {("energy",): power / light.area(matrix_world=Matrix.Identity(4))}))
            .bind(lambda _: apply_ies(light, placement.light.ies_profile, namespace, scope=scope))
        )

    return placement.power.bind(write)


def light_values(placement: PlacedLight, power: float, /) -> tuple["rna_enums.LightTypeItems", dict[RnaPath, Value]]:
    light, width = placement.light, placement.width
    temperature: dict[RnaPath, Value] = {("temperature",): light.temperature} if light.temperature is not None else {}
    shared: dict[RnaPath, Value] = {
        ("energy",): power,
        ("exposure",): light.stops,
        ("normalize",): light.normalize,
        ("color",): light.color,
        ("use_temperature",): light.temperature is not None,
        **temperature,
    }
    bulb: dict[RnaPath, Value] = {("shadow_soft_size",): width / 2.0, ("use_soft_falloff",): True}
    match light.emitter:
        case Point():
            return "POINT", {**bulb, **shared}
        case Spot(beam=beam, blend=blend):
            return "SPOT", {**bulb, ("spot_size",): beam, ("spot_blend",): blend, **shared}
        case Area(shape=shape, aspect=aspect, spread=spread):
            return "AREA", {("shape",): shape, ("size",): width, ("size_y",): width / aspect, ("spread",): spread, **shared}
        case Sun():
            return "SUN", {("angle",): light.size, **shared}


def apply_ies(light: bpy.types.Light, profile: str | None, namespace: str, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
    """Shapes a light's beam by the IES file of a fixture, or gives it back an even beam. Nodes someone else made stay as they are."""
    strength: Input = Expr(kind=bpy.types.ShaderNodeTexIES, inputs=(("Strength", 1.0),), members={"mode": "EXTERNAL", "filepath": profile}, socket="Fac") if profile else 1.0
    emission = Expr(kind=bpy.types.ShaderNodeEmission, inputs=(("Color", (1.0, 1.0, 1.0, 1.0)), ("Strength", strength)), socket="Emission")
    output = Expr(kind=bpy.types.ShaderNodeOutputLight, inputs=(("Surface", emission),), members={"is_active_output": True})

    def shape_beam(tree: bpy.types.ShaderNodeTree) -> Outcome[None]:
        return (
            Graph.of(bpy.types.ShaderNodeTree, output).bind(lambda graph: reconcile_tree(graph, tree, namespace, scope=scope)).map(lambda _: None)
            if profile or KeyedTree.of(tree, namespace).nodes
            else Ok(None)
        )

    return tree_of(light).bind(shape_beam)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TEMPERATURE", "apply_ies", "write_light"]
