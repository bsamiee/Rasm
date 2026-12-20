"""Install planned MaterialX terminals in editable Blender materials."""

from collections.abc import Callable
from contextlib import ExitStack
from itertools import starmap
from pathlib import Path
from typing import Literal

import bpy
from expression import Error, Ok, Some
from expression.collections import seq
from MaterialX.PyMaterialXCore import Node
from msgspec import Struct

from rasm.datablocks.errors import attempt
from rasm.datablocks.ids.blocks import kept_block, retained
from rasm.datablocks.rna.values import converted_value
from rasm.materials.exchange.imports.definitions import Definitions
from rasm.materials.exchange.imports.operations import PortValue
from rasm.materials.surfaces.outputs import install_surface
from rasm.nodes.controls.images import Loaded
from rasm.nodes.expressions.terms import Expr
from rasm.nodes.trees.editing import emptied, tree_of
from rasm.nodes.trees.layout import arrange_tree
from rasm.records.faults import accumulated, Fault, Faults, Outcome, Reason
from rasm.textures.errors import MaterialXError
from rasm.textures.materialx.documents import materialx_document
from rasm.textures.materialx.graph import graph_values

# --- [MODELS] -------------------------------------------------------------------------------


class MaterialPlan(Struct, frozen=True):
    """Terminals a material can show in Blender, with the faults of those it cannot."""

    surface: Expr | None = None
    displacement: Expr | None = None
    volume: Expr | None = None
    method: Literal["BUMP", "DISPLACEMENT", "BOTH"] | None = None
    faults: Faults | None = None


# --- [OPERATIONS] ---------------------------------------------------------------------------


def material_plan(path: str, read: Callable[[str], PortValue | None], /, *, method: object = None) -> Outcome[MaterialPlan]:
    """Collect usable surface, displacement and volume terminals with faults for the remaining terminals."""

    def terminal(name: str, socket: type[bpy.types.NodeSocket], /) -> Outcome[Expr | None]:
        try:
            value = read(name)
            match value.term if value is not None else None:
                case None:
                    return Ok(None)
                case Expr(socket_type=shape) as term if shape is socket:
                    return Ok(term)
                case _:
                    raise MaterialXError("incompatible Blender terminal", name)
        except (ValueError, KeyError, RuntimeError, TypeError) as cause:
            return Error(Fault.of(Reason.OUTSIDE, path, cause, member=name))

    results = tuple(starmap(terminal, (("surface", bpy.types.NodeSocketShader), ("displacement", bpy.types.NodeSocketVector), ("volume", bpy.types.NodeSocketShader))))
    surface, displacement, volume = (result.ok if isinstance(result, Ok) else None for result in results)
    faults = accumulated(results).swap().to_option().to_optional()
    if surface is displacement is volume is None:
        return Error(faults or Fault.of(Reason.ABSENT, path, member="MaterialX terminal"))
    held = converted_value(method, Literal["BUMP", "DISPLACEMENT", "BOTH"], path).default_value("DISPLACEMENT") if displacement is not None else None
    return Ok(MaterialPlan(surface, displacement, volume, held, faults))


def install_material(material: bpy.types.Material, plan: MaterialPlan, namespace: str, /) -> Outcome[bpy.types.Material]:
    """Writes the planned terminals into an unconnected material, removing every node it added on failure."""

    def install(tree: bpy.types.ShaderNodeTree, /) -> Outcome[bpy.types.Material]:
        before = frozenset(tree.nodes)
        if any(isinstance(link.to_node, bpy.types.ShaderNodeOutputMaterial) for link in tree.links):
            return Error(Fault.of(Reason.OUTSIDE, material, "a connected material output", member="an unbound material output"))
        with ExitStack() as changes:
            changes.callback(lambda: seq.iter(tree.nodes.remove)(tuple(node for node in tree.nodes if node not in before)))
            result = install_surface(material, plan.surface, namespace, displacement=plan.displacement, volume=plan.volume, method=plan.method, scope=Some(changes))
            return retained(result.bind(lambda held: Ok(held) if before else arrange_tree(tree, namespace).map(lambda _: held)), changes)

    return tree_of(material).bind(install)


def import_material(path: Path, namespace: str, /, *, material_path: str | None = None) -> Outcome[bpy.types.Material]:
    """Create an editable Blender material from the selected MaterialX definition."""

    def selected() -> tuple[Node, ...]:
        document = materialx_document(path)
        return tuple(
            material for material in document.getMaterialNodes() if material_path is None or material_path.lstrip("/") in {material.getNamePath(), f"MaterialX/Materials/{material.getName()}"}
        )

    def planned(material: Node, /) -> Outcome[MaterialPlan]:
        definitions = Definitions.of(bpy.context.scene, lambda file, tag: Loaded(path=file, tag=tag))
        resolve = graph_values(material.getDocument(), definitions.translate, definitions.port_value)
        return material_plan(material.getNamePath(), lambda name: resolve(port) if (port := material.getActiveInput(f"{name}shader")) is not None else None)

    def install(material: Node, plan: MaterialPlan, /) -> Outcome[bpy.types.Material]:
        if plan.faults:
            return Error(plan.faults)
        return kept_block(attempt(path, bpy.data.materials.new, material.getName()), lambda held: emptied(held).bind(lambda _: install_material(held, plan, namespace)))

    def single(materials: tuple[Node, ...], /) -> Outcome[bpy.types.Material]:
        match materials:
            case (material,):
                return planned(material).bind(lambda plan: install(material, plan))
            case _:
                return Error(Fault.of(Reason.OUTSIDE, path, tuple(material.getNamePath() for material in materials), member=material_path or "one MaterialX material"))

    return attempt(path, selected).bind(single)


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["MaterialPlan", "import_material", "install_material", "material_plan"]
