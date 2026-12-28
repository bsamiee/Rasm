"""Blender USD hook that completes exported materials with MaterialX and Preview Surface."""

from collections.abc import Callable, Mapping
from typing import Protocol

import bpy
from expression import Ok
from expression.collections import seq

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.units import length_scale
from rasm.materials.interchange.bindings import sdr, shade, usd
from rasm.materials.interchange.exports.materials import export_material
from rasm.materials.interchange.exports.meshes import bound_meshes
from rasm.materials.interchange.exports.networks import ShaderNetwork
from rasm.materials.interchange.exports.rasters import field_rasterizer
from rasm.materials.interchange.exports.sources import material_source, MaterialExport, MaterialSource
from rasm.records.faults import Fault, Outcome

# --- [TYPES] ----------------------------------------------------------------------------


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


# --- [OPERATIONS] -----------------------------------------------------------------------


def export_hook(scene: bpy.types.Scene, settings: Mapping[str, object], report: Callable[[str, Outcome[tuple[Fault, ...]]], None], /) -> type[bpy.types.USDHook]:
    """Completes the exported MaterialX and Preview Surface networks before Blender saves the USD stage."""
    engine = scene.render.engine
    materials: dict[object, MaterialSource] = {}

    def on_material_export(context: MaterialExportContext, material: bpy.types.Material, target: object, /) -> bool:
        path = shade.Material.GetPath(target)
        match bpy_call(path, material_source, context.export_texture, material, engine):
            case Ok(ok=source) if source is not None:
                materials[path] = source
                return True
            case Ok():
                return False
            case refused:
                report(str(path), refused.map(lambda _: ()))
                return False

    def complete(context: SceneExportContext, /) -> None:
        stage = context.get_stage()
        meshes = bound_meshes(stage, context.get_prim_map(), renamed_uv=bool(settings["rename_uvmaps"]))
        rasterize = field_rasterizer(stage)
        registry, meters_per_unit = sdr.Registry(), length_scale(scene.unit_settings)
        for path, source in materials.items():
            network = ShaderNetwork(registry, usd.Stage.GetPrimAtPath(stage, path))
            export = MaterialExport(network=network, source=source, meshes=meshes(path), meters_per_unit=meters_per_unit)
            export_material(export, rasterize, engine=engine, retain_materialx=bool(settings["generate_materialx_network"]), universal=bool(settings["generate_preview_surface"]))

    def on_export(context: SceneExportContext, /) -> bool:
        layer = usd.Stage.GetRootLayer(context.get_stage()).identifier
        outcome = bpy_call(layer, complete, context)
        seq.iter(lambda path: report(str(path), outcome.map(lambda _: ())))(materials or ((layer,) if outcome.is_error() else ()))
        return outcome.is_ok()

    name = "OpenPBRPreviewFallback"
    return type(name, (bpy.types.USDHook,), {"bl_idname": name, "bl_label": "OpenPBR Preview", "on_export": staticmethod(on_export), "on_material_export": staticmethod(on_material_export)})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["export_hook"]
