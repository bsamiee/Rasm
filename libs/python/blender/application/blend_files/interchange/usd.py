"""Material hooks and stage lifetimes for USD import and export."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from enum import Enum
from functools import partial
from pathlib import Path
from types import MappingProxyType
from typing import Protocol

import bpy
from expression import Ok, option, Some
import msgspec
from rasm.blend_files.interchange.dependencies import publish_dependencies

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.classes import entered, registered_class
from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.operators import call_operator, OperatorValue
from rasm.records.faults import accumulated, Fault, Faults, Outcome
from rasm.records.files import atomic_write

# --- [TYPES] ----------------------------------------------------------------------------


class UsdShading(Enum):
    """Native USD material networks. MaterialX also requests Preview Surface for compatible graphs."""

    NONE = False, False, False
    VIEWPORT = True, False, False
    PREVIEW = True, True, False
    MATERIALX = True, True, True

    @property
    def settings(self) -> dict[str, bool]:
        """Retains named UV maps for shader primvar bindings and selects the native material writers."""
        materials, preview, materialx = self.value
        return {"export_materials": materials, "generate_preview_surface": preview, "generate_materialx_network": materialx, "rename_uvmaps": False}


class UsdImport(msgspec.Struct, frozen=True, kw_only=True):
    """Imported scene and the render-context result for each attempted material."""

    path: Path
    editable: tuple[str, ...] = ()
    fallbacks: Mapping[str, Faults] = MappingProxyType({})


class ExportHook(Protocol):
    """Builds the hook that completes exported material networks before Blender saves the stage."""

    def __call__(self, *, engine: str, renamed_uv: bool, retain_materialx: bool, universal: bool, report: Callable[[Outcome[None]], None]) -> type[bpy.types.USDHook]:
        """Translates materials shaded for `engine`, reporting each refused material and the finished stage."""


class ImportHook(Protocol):
    """Builds the hook that replaces imported shaders with editable materials."""

    def __call__(self, identity: Identity, /, *, scene: bpy.types.Scene, copy_textures: bool, report: Callable[[str, Faults | None], None]) -> type[bpy.types.USDHook]:
        """Translates materials for `scene`, reporting each prim path with its faults or `None` once editable."""


# --- [OPERATIONS] -----------------------------------------------------------------------


def write_stage[T](path: Path, read: Callable[[str], object], run: Callable[[Path, Mapping[str, bool]], Outcome[T]], /, *, engine: str, hook: ExportHook | None) -> Outcome[Path]:
    """Publishes a staged USD file only after its material hook and dependencies succeed. Preview Surface and MaterialX networks require `hook`."""
    preview, retain = bool(read("generate_preview_surface")), bool(read("generate_materialx_network"))
    destination = Path(bpy.path.abspath(str(path))).absolute()
    destination = destination.parent.resolve() / destination.name
    relative = bool(read("relative_paths"))
    projections: list[Outcome[None]] = []

    def hooked(scope: ExitStack) -> Outcome[None]:
        return (
            option
            .of_optional(hook)
            .to_result_with(lambda: Fault.of(BlenderReason.REQUIRED, "material hook for Preview Surface or MaterialX networks"))
            .bind(lambda build: bpy_call(path, build, engine=engine, renamed_uv=bool(read("rename_uvmaps")), retain_materialx=retain, universal=preview, report=projections.append))
            .bind(partial(registered_class, scope))
        )

    def staged(layer: Path) -> Outcome[None]:
        def publish() -> Outcome[None]:
            return Ok(None) if layer.suffix.casefold() == ".usdz" else bpy_call(destination, publish_dependencies, layer, destination, relative=relative).bind(lambda outcome: outcome)

        with ExitStack() as scope:
            changes = hooked(scope).map(lambda _: {} if retain else {"generate_materialx_network": True}) if read("export_materials") and (preview or retain) else Ok({})
            return changes.bind(lambda settings: run(layer, settings)).bind(lambda _: accumulated(projections)).bind(lambda _: publish())

    return atomic_write(destination, staged).map(lambda _: path)


def usd_imported(path: Path, identity: Identity, /, *, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, hook: ImportHook | None, **params: OperatorValue) -> Outcome[UsdImport]:
    """Import a stage and report which materials `hook` made editable or left to the native fallback. `None` keeps every native material."""
    operator = bpy.ops.wm.usd_import
    materials: dict[str, Faults | None] = {}

    def run() -> Outcome[UsdImport]:
        return call_operator(operator, {**params, "filepath": str(path)}, override=Some(bpy.context.temp_override(scene=scene, view_layer=view_layer))).map(
            lambda _: UsdImport(
                path=path,
                editable=tuple(sorted(prim for prim, fault in materials.items() if fault is None)),
                fallbacks=MappingProxyType({prim: fault for prim, fault in sorted(materials.items()) if fault is not None}),
            )
        )

    if hook is None or not params.get("import_materials", True):
        return run()
    with ExitStack() as scope:
        return (
            bpy_call(path, hook, identity, scene=scene, copy_textures=params.get("import_textures_mode") != "IMPORT_NONE", report=materials.__setitem__)
            .bind(lambda kind: entered(identity, scope, (kind,)))
            .bind(lambda _: run())
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ExportHook", "ImportHook", "UsdImport", "UsdShading", "usd_imported", "write_stage"]
