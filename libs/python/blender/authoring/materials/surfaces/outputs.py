"""Material output terminals, AOVs and displacement methods."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from types import MappingProxyType
from typing import Final, Literal

import bpy
from expression import NOTHING, Option, Some
from rasm.materials.surfaces.closures import ports
from rasm.nodes.expressions.terms import Expr, Term

from rasm.datablocks.ids.blocks import retained
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.nodes.expressions.lowering import lower_expressions
from rasm.nodes.graphs.topology import OUTPUTS
from rasm.nodes.trees.editing import tree_of
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import combined, Outcome

# --- [VALUES] ---------------------------------------------------------------------------

DISPLACEMENT_METHOD: Final = Descriptor.of(bpy.types.Material, ("displacement_method",), bpy.types.EnumProperty)

# --- [OPERATIONS] -----------------------------------------------------------------------


def install_surface(
    held: bpy.types.Material,
    shader: Term,
    namespace: str,
    /,
    *,
    displacement: Term | None = None,
    volume: Term = None,
    thickness: Term = None,
    targets: Mapping[Literal["EEVEE", "CYCLES"], Mapping[Literal["Surface", "Volume", "Displacement", "Thickness"], Term]] = MappingProxyType({}),
    method: Literal["BUMP", "DISPLACEMENT", "BOTH"] | None = None,
    aovs: Iterable[Expr] = (),
    scope: Option[ExitStack] = NOTHING,
) -> Outcome[bpy.types.Material]:
    """Installs the default terminal and optional renderer-specific install_surface, volume and displacement."""
    shared: dict[str, Term] = {"Surface": shader, "Volume": volume, "Displacement": displacement, "Thickness": thickness}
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
        return retained(
            combined(lower_expressions(bpy.types.ShaderNodeTree, *outputs, *aovs), tree_of(held))
            .bind(lambda graph, tree: reconcile_tree(graph, tree, namespace, scope=Some(rollback)))
            .bind(lambda _: DISPLACEMENT_METHOD.write(held, mode))
            .map(lambda prior: prior.map(lambda value: rollback.callback(DISPLACEMENT_METHOD.write, held, value)))
            .map(lambda _: held),
            rollback,
            scope,
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["install_surface"]
