"""Blender USD hook that replaces imported shaders with editable MaterialX materials."""

from collections.abc import Callable
from contextlib import ExitStack
from contextvars import ContextVar
from functools import cache
from typing import Final, override, Protocol

import bpy
from expression import Error, Ok, Option
from expression.collections import seq
from rasm.image_data.sources.tags import Tag

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.errors import bpy_call
from rasm.materials.exchange.bindings import ar, shade, usd
from rasm.materials.exchange.imports.definitions import Definitions
from rasm.materials.exchange.imports.materials import install_material, MaterialPlan
from rasm.materials.exchange.imports.usd_graphs import material_plans
from rasm.nodes.controls.images import Loaded
from rasm.records.faults import Fault, Faults, Outcome, Reason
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


class PackagedImage(Loaded, frozen=True, kw_only=True):
    """Image inside a USD package that Blender's importer copies out when a node takes it."""

    @override
    def apply(self, live: bpy.types.Node, namespace: str, scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        return (
            bpy_call(self.path, TEXTURE_IMPORT.get(), str(self.path))
            .bind(lambda file: Loaded(path=file[0], packed=file[1], tag=self.tag).reconcile(live, namespace, scope=scope, rollback=rollback))
            .map(lambda _: None)
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def import_hook(identity: Identity, /, *, copy_textures: bool, report: Callable[[str, Faults | None], None], scene: bpy.types.Scene | None = None) -> type[bpy.types.USDHook]:
    """Install editable MaterialX shaders during USD import and report the fallback for each material."""

    def declared(path: str, tag: Tag, /) -> Loaded:
        packaged = ar.IsPackageRelativePath(path)
        if packaged and not copy_textures:
            raise MaterialXError("MaterialX image requires package texture import", path)
        return (PackagedImage if packaged else Loaded)(path=path, tag=tag)

    @cache
    def planner(target: bpy.types.Scene | None, /) -> Callable[[object], Outcome[MaterialPlan]]:
        return material_plans(Definitions.of(target, declared))

    def planned(source: object, /) -> Outcome[MaterialPlan]:
        return planner(bpy.context.scene if scene is None else scene)(source)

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
            result = planned(source).bind(lambda plan: install_material(material, plan, identity.manifest.id).map(lambda _: plan))
            installed[shade.Material.GetPath(source)] = result
            return result.is_ok()
        finally:
            TEXTURE_IMPORT.reset(token)

    def completed(context: SceneImportContext, /) -> bool:
        stage = context.get_stage()
        created = {path for path, blocks in context.get_prim_map().items() if any(isinstance(block, bpy.types.Material) for block in blocks)}

        def faults(path: object, /) -> Faults | None:
            match installed.get(path):
                case Ok(plan):
                    return plan.faults
                case Error(refused):
                    return refused
                case _:
                    match planned(shade.Material(usd.Stage.GetPrimAtPath(stage, path))):
                        case Error(refused):
                            return refused
                        case Ok(plan) if plan.faults:
                            return plan.faults
                        case _:
                            return Fault.of(Reason.FAILED, str(path), "Blender skipped editable material installation")

        seq.iter(lambda path: report(str(path), faults(path)))(created | installed.keys())
        return True

    name = identity.name(bpy.types.USDHook, "open_pbr")
    return type(
        name,
        (bpy.types.USDHook,),
        {"bl_idname": name, "bl_label": "MaterialX Surface", "material_import_poll": staticmethod(poll), "on_material_import": staticmethod(install), "on_import": staticmethod(completed)},
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["import_hook"]
