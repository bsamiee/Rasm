"""Blender USD hook that completes exported materials with MaterialX and Preview Surface."""

from collections.abc import Callable, Mapping
from typing import Protocol

import bpy
from expression import Ok
import PyOpenColorIO

from rasm.datablocks.errors import attempt
from rasm.datablocks.rna.units import length_scale
from rasm.materials.exchange.bindings import sdr, shade, usd
from rasm.materials.exchange.exports.materials import export_material
from rasm.materials.exchange.exports.meshes import bound_meshes
from rasm.materials.exchange.exports.networks import ShaderNetwork
from rasm.materials.exchange.exports.rasters import field_rasterizer
from rasm.materials.exchange.exports.sources import material_source, MaterialExport, MaterialSource, SocketSources
from rasm.nodes.trees.traversal import upstream
from rasm.records.faults import Outcome
from rasm.textures.errors import MaterialXError

# --- [TYPES] --------------------------------------------------------------------------------


class MaterialExportContext(Protocol):
    """Blender context around one exported material."""

    def export_texture(self, image: bpy.types.Image, /) -> str:
        """Writes an image beside the stage, returning its asset path."""


class SceneExportContext(Protocol):
    """Blender context after a whole stage exported, before it saves."""

    def get_stage(self) -> object:
        """Returns the exported stage."""

    def get_depsgraph(self) -> bpy.types.Depsgraph:
        """Returns the dependency graph behind the stage."""

    def get_prim_map(self) -> Mapping[object, list[bpy.types.ID]]:
        """Returns the data-blocks behind each prim path."""


# --- [OPERATIONS] ---------------------------------------------------------------------------


def export_hook(*, renamed_uv: bool, retain_materialx: bool, universal: bool, report: Callable[[Outcome[None]], None], engine: str = "CYCLES") -> type[bpy.types.USDHook]:
    """Complete the exported MaterialX and Preview Surface networks before Blender saves the USD stage."""
    sockets = SocketSources(upstream())
    materials: dict[object, MaterialSource] = {}

    def on_material_export(context: MaterialExportContext, material: bpy.types.Material, target: object, /) -> bool:
        path = shade.Material.GetPath(target)
        match attempt(path, material_source, sockets, context.export_texture, material, engine):
            case Ok(ok=source) if source is not None:
                materials[path] = source
                return True
            case Ok():
                return False
            case refused:
                report(refused.map(lambda _: None))
                return False

    def complete(context: SceneExportContext, /) -> None:
        stage, scene = context.get_stage(), context.get_depsgraph().scene
        meshes = bound_meshes(stage, context.get_prim_map(), renamed_uv=renamed_uv)
        rasterize = field_rasterizer(stage, PyOpenColorIO.GetCurrentConfig())
        if scene is None:
            raise MaterialXError(stage, "missing export scene")
        registry, meters_per_unit = sdr.Registry(), length_scale(scene.unit_settings)
        for path, source in materials.items():
            network = ShaderNetwork(registry, usd.Stage.GetPrimAtPath(stage, path))
            export = MaterialExport(network=network, source=source, meshes=meshes(path), meters_per_unit=meters_per_unit)
            export_material(export, rasterize, engine=engine, retain_materialx=retain_materialx, universal=universal)

    def on_export(context: SceneExportContext, /) -> bool:
        outcome = attempt(usd.Stage.GetRootLayer(context.get_stage()).identifier, complete, context)
        report(outcome)
        return outcome.is_ok()

    name = "OpenPBRPreviewFallback"
    return type(name, (bpy.types.USDHook,), {"bl_idname": name, "bl_label": "OpenPBR Preview", "on_export": staticmethod(on_export), "on_material_export": staticmethod(on_material_export)})


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["export_hook"]
