"""Blender USD hook that replaces imported shaders with editable MaterialX materials."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from contextvars import ContextVar
from functools import cache
from typing import Final, override, Protocol

import bpy
from expression import Error, Ok, Option
from expression.collections import seq
from rasm.nodes.settings.images import FileImage

from rasm.addons.addon import Addon
from rasm.datablocks.errors import bpy_call
from rasm.image_data.settings import ImageSettings
from rasm.materials.interchange.bindings import ar, shade, usd
from rasm.materials.interchange.imports.definitions import Definitions
from rasm.materials.interchange.imports.materials import install_material, MaterialPlan
from rasm.materials.interchange.imports.usd_graphs import material_plans
from rasm.records.faults import Fault, Outcome, Reason
from rasm.textures.errors import MaterialXError

# --- [VALUES] ---------------------------------------------------------------------------

TEXTURE_IMPORT: Final[ContextVar[Callable[[str], tuple[str, bool]]]] = ContextVar("materialx_texture_import")

# --- [TYPES] ----------------------------------------------------------------------------


class MaterialImportContext(Protocol):
    """Blender context around one imported material."""

    def import_texture(self, asset_path: str, /) -> tuple[str, bool]:
        """Copies a texture out of its package, returning its new path and whether Blender packs it."""


class SceneImportContext(Protocol):
    """Blender context after a whole stage imported."""

    def get_stage(self) -> object:
        """Returns the imported stage."""

    def get_prim_map(self) -> dict[object, list[bpy.types.ID]]:
        """Returns the data-blocks Blender created by prim path."""


class PackagedImage(FileImage, frozen=True, kw_only=True):
    """Image inside a USD package that Blender's importer copies out when a node takes it."""

    @override
    def apply(self, live: bpy.types.Node, namespace: str, scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        return (
            bpy_call(self.path, TEXTURE_IMPORT.get(), str(self.path))
            .bind(lambda file: FileImage(path=file[0], packed=file[1], settings=self.settings).reconcile(live, namespace, scope=scope, rollback=rollback))
            .map(lambda _: None)
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def import_hook(addon: Addon, scene: bpy.types.Scene, settings: Mapping[str, object], report: Callable[[str, Outcome[tuple[Fault, ...]]], None], /) -> type[bpy.types.USDHook]:
    """Installs editable MaterialX shaders during USD import, and reports what each lost or why Blender's own stands."""

    def declared(path: str, reading: ImageSettings, /) -> FileImage:
        packaged = ar.IsPackageRelativePath(path)
        if packaged and settings["import_textures_mode"] == "IMPORT_NONE":
            raise MaterialXError("MaterialX image requires package texture import", path)
        return (PackagedImage if packaged else FileImage)(path=path, settings=reading)

    @cache
    def planner() -> Callable[[object], Outcome[MaterialPlan]]:
        return material_plans(Definitions.of(scene, declared))

    def planned(source: object, /) -> Outcome[MaterialPlan]:
        return planner()(source)

    installed: dict[object, Outcome[MaterialPlan]] = {}

    def poll(_context: MaterialImportContext, material: object, /) -> bool:
        match planned(material):
            case Ok(plan):
                return plan.surface is not None or not shade.Material.ComputeSurfaceSource(material)[0]
            case _:
                return False

    def install(context: MaterialImportContext, material: bpy.types.Material, source: object, /) -> bool:
        token = TEXTURE_IMPORT.set(cache(context.import_texture))
        try:
            result = planned(source).bind(lambda plan: install_material(material, plan, addon.manifest.id).map(lambda _: plan))
            installed[shade.Material.GetPath(source)] = result
            return result.is_ok()
        finally:
            TEXTURE_IMPORT.reset(token)

    def completed(context: SceneImportContext, /) -> bool:
        stage = context.get_stage()
        created = {path for path, blocks in context.get_prim_map().items() if any(isinstance(block, bpy.types.Material) for block in blocks)}

        def translated(path: object, /) -> Outcome[tuple[Fault, ...]]:
            match installed.get(path):
                case None:
                    skipped = planned(shade.Material(usd.Stage.GetPrimAtPath(stage, path)))
                    return skipped.bind(lambda plan: Error(plan.faults or Fault.of(Reason.FAILED, str(path), "Blender skipped editable material installation")))
                case result:
                    return result.map(lambda plan: plan.faults or ())

        seq.iter(lambda path: report(str(path), translated(path)))(created | installed.keys())
        return True

    name = addon.name(bpy.types.USDHook, "open_pbr")
    return type(
        name,
        (bpy.types.USDHook,),
        {"bl_idname": name, "bl_label": "MaterialX Surface", "material_import_poll": staticmethod(poll), "on_material_import": staticmethod(install), "on_import": staticmethod(completed)},
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["import_hook"]
