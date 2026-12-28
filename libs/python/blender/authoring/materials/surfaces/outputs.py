"""The output of a material: its surface, volume and displacement, and the subdivision that gives relief a mesh to stand on."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from types import MappingProxyType
from typing import Final, Literal

import bpy
from expression import Some
import numpy

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.ownership import property_identifier
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.writes import write
from rasm.materials.surfaces.closures import ports
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.groups.graphs import Graph, OUTPUTS
from rasm.nodes.trees.editing import tree_of
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import combined, Outcome
from rasm.records.transactions import commit, unwrap

# --- [VALUES] ---------------------------------------------------------------------------

DISPLACEMENT_METHOD: Final = Descriptor.of(bpy.types.Material, "displacement_method", bpy.types.EnumProperty)

# --- [OPERATIONS] -----------------------------------------------------------------------


def install_surface(
    held: bpy.types.Material,
    shader: Input,
    namespace: str,
    /,
    *,
    displacement: Input | None = None,
    volume: Input = None,
    thickness: Input = None,
    targets: Mapping[Literal["EEVEE", "CYCLES"], Mapping[Literal["Surface", "Volume", "Displacement", "Thickness"], Input]] = MappingProxyType({}),
    method: Literal["BUMP", "DISPLACEMENT", "BOTH"] | None = None,
    aovs: Iterable[Expr] = (),
    scope: ExitStack | None = None,
) -> Outcome[bpy.types.Material]:
    """Installs the default terminal and optional renderer-specific install_surface, volume and displacement."""
    shared: dict[str, Input] = {"Surface": shader, "Volume": volume, "Displacement": displacement, "Thickness": thickness}
    outputs = tuple(
        Expr(
            kind=bpy.types.ShaderNodeOutputMaterial,
            inputs=tuple(ports((shared | dict(override)).items()).items()),
            members={"target": target, "is_active_output": True},
            key=Some(OUTPUTS if target == "ALL" else f"{OUTPUTS}_{target.lower()}"),
        )
        for target, override in (("ALL", {}), *targets.items())
    )
    heights = tuple(term for term in (displacement, *(inputs.get("Displacement") for inputs in targets.values())) if term is not None)
    object_maps = heights and all(isinstance(term, Expr) and term.kind is bpy.types.ShaderNodeDisplacement and term.members.get("space") == "OBJECT" for term in heights)
    mode = method or ("BOTH" if object_maps else "DISPLACEMENT" if heights else DISPLACEMENT_METHOD.prop.default)
    with ExitStack() as rollback:
        return commit(
            combined(Graph.of(bpy.types.ShaderNodeTree, *outputs, *aovs), tree_of(held))
            .bind(lambda graph, tree: reconcile_tree(graph, tree, namespace, scope=rollback))
            .bind(lambda _: DISPLACEMENT_METHOD.write(held, mode))
            .map(lambda prior: prior.map(lambda value: rollback.callback(DISPLACEMENT_METHOD.write, held, value)))
            .map(lambda _: held),
            rollback,
            scope,
        )


# --- [SUBDIVISION]


def subdivided(receiver: bpy.types.Object, material: bpy.types.Material, spacing_m: float | None, namespace: str, /, *, meters_per_unit: float = 1.0, scope: ExitStack | None = None) -> Outcome[None]:
    """Divides an object until its edges are at most `spacing_m` meters long while a material on it asks for that, `None` ending the request.

    An object takes the finest spacing its slots ask for and keeps one modifier through renames.
    Render engines divide it as they load the object, so the evaluated mesh stays as it was.

    Returns:
        Nothing, or the fault of a receiver that refuses the modifier.
    """
    with ExitStack() as rollback:
        return commit(bpy_call(receiver, _spaced, rollback, receiver, material, spacing_m, meters_per_unit, property_identifier(namespace, "surface_displacement")), rollback, scope)


def _spaced(scope: ExitStack, receiver: bpy.types.Object, material: bpy.types.Material, spacing_m: float | None, meters_per_unit: float, key: str, /) -> None:
    _marked(scope, material, key, spacing_m)
    spacing = min((float(length) for slot in receiver.material_slots if slot.material is not None and (length := slot.material.get(key)) is not None), default=None)
    uid = receiver.get(key)
    held = next((item for item in receiver.modifiers if item.persistent_uid == uid and isinstance(item, bpy.types.SubsurfModifier)), None)
    if spacing is None:
        if held is not None:
            receiver.modifiers.remove(held)
        _marked(scope, receiver, key, None)
        return
    modifier = held or receiver.modifiers.new(material.name, "SUBSURF")
    if not isinstance(modifier, bpy.types.SubsurfModifier):
        raise TypeError(modifier)
    if held is None:
        scope.callback(receiver.modifiers.remove, modifier)
    unwrap(
        write(
            modifier,
            {
                "subdivision_type": "SIMPLE",
                "uv_smooth": "NONE",
                "levels": 0,
                "use_adaptive_subdivision": True,
                "adaptive_space": "OBJECT",
                "adaptive_object_edge_length": spacing / meters_per_unit / float(numpy.linalg.norm(numpy.asarray(receiver.matrix_world.to_3x3(), dtype=numpy.float64), ord=2)),
            },
            scope=scope,
        )
    )
    _marked(scope, receiver, key, modifier.persistent_uid)


def _marked(scope: ExitStack, owner: bpy.types.Object | bpy.types.Material, key: str, value: float | None, /) -> None:
    """Writes or clears a custom property and restores the one it replaced with the scope."""
    prior = owner.get(key)
    if value is None:
        owner.pop(key, None)
    else:
        owner[key] = value
    if prior is None:
        scope.callback(owner.pop, key, None)
    else:
        scope.callback(owner.__setitem__, key, prior)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["install_surface"]
