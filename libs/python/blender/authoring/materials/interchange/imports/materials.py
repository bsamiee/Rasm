"""Install planned MaterialX terminals in editable Blender materials."""

from collections.abc import Callable, Iterable
from contextlib import ExitStack
from itertools import starmap
from pathlib import Path
from typing import Literal

import bpy
from expression import Error, Ok, Some
from expression.collections import seq
from MaterialX.PyMaterialXCore import Document, Node
from msgspec import Struct
from rasm.nodes.expressions.values import Expr
from rasm.nodes.settings.images import FileImage

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id
from rasm.materials.interchange.imports.definitions import Definitions, Instance
from rasm.materials.interchange.imports.operations import PortValue
from rasm.materials.surfaces.outputs import install_surface
from rasm.nodes.trees.editing import emptied, tree_of
from rasm.nodes.trees.layout import arrange_tree
from rasm.records.faults import accumulated, converted_value, Fault, Faults, Outcome, Reason
from rasm.records.transactions import commit
from rasm.textures.errors import MaterialXError
from rasm.textures.materialx.documents import read_document

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialPlan(Struct, frozen=True):
    """Terminals a material can show in Blender, with the faults of those it cannot."""

    surface: Expr | None = None
    displacement: Expr | None = None
    volume: Expr | None = None
    thickness: Expr | None = None
    method: Literal["BUMP", "DISPLACEMENT", "BOTH"] | None = None
    faults: Faults | None = None


# --- [OPERATIONS] -----------------------------------------------------------------------


def material_plan(path: str, read: Callable[[str], PortValue | None], /, *, method: object = None) -> Outcome[MaterialPlan]:
    """Collect each usable Blender material output and the faults of the remaining terminals."""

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
        except (LookupError, RuntimeError, TypeError, ValueError) as cause:
            return Error(Fault.of(Reason.OUTSIDE, path, cause, member=name))

    slots = (("surface", bpy.types.NodeSocketShader), ("displacement", bpy.types.NodeSocketVector), ("volume", bpy.types.NodeSocketShader), ("thickness", bpy.types.NodeSocketFloat))
    results = tuple(starmap(terminal, slots))
    surface, displacement, volume, thickness = (result.ok if isinstance(result, Ok) else None for result in results)
    faults = accumulated(results).swap().to_option().to_optional()
    if surface is displacement is volume is thickness is None:
        return Error(faults or Fault.of(Reason.ABSENT, path, member="MaterialX terminal"))
    held = converted_value(Literal["BUMP", "DISPLACEMENT", "BOTH"], path, method).default_value("DISPLACEMENT") if displacement is not None else None
    return Ok(MaterialPlan(surface, displacement, volume, thickness, held, faults))


def install_material(material: bpy.types.Material, plan: MaterialPlan, namespace: str, /) -> Outcome[bpy.types.Material]:
    """Writes the planned terminals into an unconnected material, removing every node it added on failure."""

    def install(tree: bpy.types.ShaderNodeTree, /) -> Outcome[bpy.types.Material]:
        before = frozenset(tree.nodes)
        if any(isinstance(link.to_node, bpy.types.ShaderNodeOutputMaterial) for link in tree.links):
            return Error(Fault.of(Reason.OUTSIDE, material, "a connected material output", member="an unbound material output"))
        with ExitStack() as changes:
            changes.callback(lambda: seq.iter(tree.nodes.remove)(tuple(node for node in tree.nodes if node not in before)))
            result = install_surface(material, plan.surface, namespace, displacement=plan.displacement, volume=plan.volume, thickness=plan.thickness, method=plan.method, scope=Some(changes))
            return commit(result.bind(lambda held: Ok(held) if before else arrange_tree(tree, namespace).map(lambda _: held)), changes)

    return tree_of(material).bind(install)


def import_material(path: Path, namespace: str, /, *, material_path: str | None = None, uv_maps: Iterable[str] = ()) -> Outcome[bpy.types.Material]:
    """Create an editable MaterialX surface, using the receiving mesh's UV layers for named coordinates."""

    def planned(material: Node, /) -> Outcome[MaterialPlan]:
        definitions = Definitions.of(bpy.context.scene, lambda file, settings: FileImage(path=file, settings=settings))
        charts = frozenset(uv_maps)
        instance = Instance(meters_per_unit=definitions.scene_scale, charts=lambda: charts)
        resolve = definitions.reader(material.getDocument(), instance)

        def terminal(name: str, /) -> PortValue | None:
            port = material.getActiveInput(f"{name}shader")
            return resolve(port) if port is not None else None

        return material_plan(material.getNamePath(), terminal)

    def install(material: Node, plan: MaterialPlan, /) -> Outcome[bpy.types.Material]:
        if plan.faults:
            return Error(plan.faults)
        return build_id(bpy_call(path, bpy.data.materials.new, material.getName()), lambda held: emptied(held).bind(lambda _: install_material(held, plan, namespace)))

    def selected(document: Document, /) -> Outcome[bpy.types.Material]:
        materials = tuple(
            material for material in document.getMaterialNodes() if material_path is None or material_path.lstrip("/") in {material.getNamePath(), f"MaterialX/Materials/{material.getName()}"}
        )
        match materials:
            case (material,):
                return planned(material).bind(lambda plan: install(material, plan))
            case _:
                return Error(Fault.of(Reason.OUTSIDE, path, tuple(material.getNamePath() for material in materials), member=material_path or "one MaterialX material"))

    return bpy_call(path, read_document, path).bind(selected)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["import_material"]
