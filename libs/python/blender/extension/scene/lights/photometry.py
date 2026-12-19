"""Light energy, emitter dimensions, temperature, and IES shader profiles."""

from typing import TYPE_CHECKING

import bpy
from expression import Ok

from rasm.records.faults import Outcome
from rasm.rendering.lighting.rigs import Disk, PlacedLight, Point, Spot, Sun

from ...data.lifecycle.identity import Identity
from ...data.rna.descriptors import Value
from ...data.rna.paths import RnaPath
from ...nodes import reconcile
from ...nodes.addressing import owned
from ...nodes.expressions import lowered
from ...nodes.terms import Expr
from ...nodes.trees import tree_of

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

from ...data.rna.definitions import redeclared
from ...data.rna.descriptors import Descriptor
from ...nodes.terms import Term

# --- [CONSTANTS] ------------------------------------------------------------------------

TEMPERATURE = redeclared(Descriptor.of(bpy.types.Light, ("temperature",), bpy.types.FloatProperty).prop)

# --- [OPERATIONS] -----------------------------------------------------------------------


def emitted(placement: PlacedLight, power: float) -> tuple["rna_enums.LightTypeItems", dict[RnaPath, Value]]:
    """Returns the Blender light kind and RNA values for a photometric placement."""
    light = placement.light
    temperature: dict[RnaPath, Value] = {("temperature",): light.temperature} if light.temperature is not None else {}
    shared: dict[RnaPath, Value] = {
        ("energy",): power,
        ("exposure",): light.exposure,
        ("normalize",): light.normalize,
        ("color",): light.color,
        ("use_temperature",): light.use_temperature,
        **temperature,
    }
    match light.emitter:
        case Point():
            return "POINT", {("shadow_soft_size",): placement.radius, **shared}
        case Spot(cone=cone, blend=blend):
            return "SPOT", {("shadow_soft_size",): placement.radius, ("spot_size",): cone, ("spot_blend",): blend, **shared}
        case Disk(spread=spread):
            return "AREA", {("shape",): "DISK", ("size",): 2.0 * placement.radius, ("spread",): spread, **shared}
        case Sun():
            return "SUN", {("angle",): light.size, **shared}


def ies_reconciled(light: bpy.types.Light, profile: str | None, identity: Identity, /) -> Outcome[None]:
    """Applies an IES profile or restores white emission in an owned light node tree."""

    def configured(tree: bpy.types.NodeTree, strength: Term, /) -> Outcome[None]:
        emission = Expr(kind=bpy.types.ShaderNodeEmission, inputs=(("Color", (1.0, 1.0, 1.0, 1.0)), ("Strength", strength)), socket="Emission")
        output = Expr(kind=bpy.types.ShaderNodeOutputLight, inputs=(("Surface", emission),), members={"is_active_output": True})
        return lowered(bpy.types.ShaderNodeTree, output).bind(lambda graph: reconcile.reconciled(graph, tree, identity)).map(lambda _: None)

    match profile, light.node_tree:
        case str(path), _ if path:
            ies = Expr(kind=bpy.types.ShaderNodeTexIES, inputs=(("Strength", 1.0),), members={"mode": "EXTERNAL", "filepath": path}, socket="Fac")
            return tree_of(light).bind(lambda tree: configured(tree, ies))
        case _, bpy.types.NodeTree() as tree if owned(tree, identity):
            return configured(tree, 1.0)
        case _:
            return Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TEMPERATURE", "emitted", "ies_reconciled"]
