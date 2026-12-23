"""Read generated group inputs and outputs in their native lifetime."""

from functools import partial
from typing import Literal

import bpy

from rasm.datablocks.rna.paths import RnaPath, Struct, struct_at
from rasm.records.faults import Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------

type RuntimeNodeOwner = bpy.types.NodesModifier | bpy.types.SceneCompositorEffect | bpy.types.SequencerCompositorModifierData | bpy.types.CompositorStrip

# --- [OPERATIONS] -----------------------------------------------------------------------


def runtime_properties(owner: RuntimeNodeOwner, branch: Literal["inputs", "outputs", "panels"], /) -> Outcome[Struct]:
    """Reads a generated property group from the current native owner."""
    return runtime_at(owner, (branch,))


def runtime_socket(owner: RuntimeNodeOwner, identifier: str, /, *, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Outcome[Struct]:
    """Reads a live input or output property by the interface socket's native identifier."""
    return runtime_at(owner, ("inputs" if side == "INPUT" else "outputs", identifier))


def runtime_at(owner: RuntimeNodeOwner, path: RnaPath, /) -> Outcome[Struct]:
    """Resolve a path within the runtime properties of a node group user."""
    return struct_at(owner, ("properties", *path), bpy.types.bpy_struct).to_result_with(partial(Fault.of, Reason.ABSENT, owner, member=path[-1]))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RuntimeNodeOwner", "runtime_at", "runtime_properties", "runtime_socket"]
