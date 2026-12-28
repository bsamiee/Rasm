"""Blender light values of placed lamps, and their IES profiles."""

from typing import TYPE_CHECKING

import bpy
from expression import Ok

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.rna.definitions import redeclared
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.values import Value
from rasm.lighting.rigs.emitters import Area, Point, Spot, Sun
from rasm.lighting.rigs.placement import PlacedLight
from rasm.nodes.expressions.lowering import lower_expressions
from rasm.nodes.expressions.terms import Expr, Term
from rasm.nodes.trees.editing import tree_of
from rasm.nodes.trees.ownership import owned
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import Outcome

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

TEMPERATURE = redeclared(Descriptor.of(bpy.types.Light, ("temperature",), bpy.types.FloatProperty).prop)

# --- [OPERATIONS] -----------------------------------------------------------------------


def emitted(placement: PlacedLight, power: float) -> tuple["rna_enums.LightTypeItems", dict[RnaPath, Value]]:
    """Returns the Blender light type and RNA values of a placed lamp, its stops as the light's exposure."""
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


def ies_reconciled(light: bpy.types.Light, profile: str | None, identity: Identity, /) -> Outcome[None]:
    """Applies an IES profile or restores white emission in an owned light node tree."""

    def configured(tree: bpy.types.NodeTree, strength: Term, /) -> Outcome[None]:
        emission = Expr(kind=bpy.types.ShaderNodeEmission, inputs=(("Color", (1.0, 1.0, 1.0, 1.0)), ("Strength", strength)), socket="Emission")
        output = Expr(kind=bpy.types.ShaderNodeOutputLight, inputs=(("Surface", emission),), members={"is_active_output": True})
        return lower_expressions(bpy.types.ShaderNodeTree, output).bind(lambda graph: reconcile_tree(graph, tree, identity.manifest.id)).map(lambda _: None)

    if profile is not None and profile:
        ies = Expr(kind=bpy.types.ShaderNodeTexIES, inputs=(("Strength", 1.0),), members={"mode": "EXTERNAL", "filepath": profile}, socket="Fac")
        return tree_of(light).bind(lambda tree: configured(tree, ies))
    tree = light.node_tree
    return configured(tree, 1.0) if tree is not None and owned(tree, identity.manifest.id) else Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TEMPERATURE", "emitted", "ies_reconciled"]
