"""Adaptive subdivision that gives a displaced material the mesh its relief needs."""

from contextlib import ExitStack

import bpy
import numpy

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.ownership import property_identifier
from rasm.datablocks.rna.writes import write
from rasm.records.faults import Outcome
from rasm.records.transactions import commit, unwrap

# --- [OPERATIONS] -----------------------------------------------------------------------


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

__all__ = ["subdivided"]
