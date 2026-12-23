"""Material hooks and stage lifetimes for USD import and export."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from enum import Enum
from functools import partial
from importlib import import_module
from pathlib import Path
from types import MappingProxyType

import bpy
from expression import Error, Ok, Some
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.classes import entered, registered_class
from rasm.blend_files.interchange.dependencies import publish_dependencies
from rasm.datablocks.errors import attempt, HostReason
from rasm.datablocks.operators import called, Setting
from rasm.records.faults import accumulated, Fault, Faults, Outcome
from rasm.records.stores import committed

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


# --- [OPERATIONS] -----------------------------------------------------------------------


def write_stage[T](path: Path, read: Callable[[str], object], run: Callable[[Path, Mapping[str, bool]], Outcome[T]], /, *, engine: str) -> Outcome[Path]:
    """Publishes a staged USD file only after its material hooks and dependencies succeed."""
    preview, retain = bool(read("generate_preview_surface")), bool(read("generate_materialx_network"))
    destination = Path(bpy.path.abspath(str(path))).absolute()
    destination = destination.parent.resolve() / destination.name
    relative = bool(read("relative_paths"))
    projections: list[Outcome[None]] = []

    def hook() -> Outcome[type[bpy.types.USDHook]]:
        try:
            hooks = import_module("rasm.materials.exchange.exports.usd_hook")
        except ImportError as error:
            return Error(Fault.of(HostReason.REQUIRED, error.name, error))
        return attempt(path, hooks.export_hook, engine=engine, renamed_uv=bool(read("rename_uvmaps")), retain_materialx=retain, universal=preview, report=projections.append)

    def staged(layer: Path) -> Outcome[None]:
        def publish() -> Outcome[None]:
            return Ok(None) if layer.suffix.casefold() == ".usdz" else attempt(destination, publish_dependencies, layer, destination, relative=relative).bind(lambda outcome: outcome)

        with ExitStack() as scope:
            changes = (
                hook().bind(partial(registered_class, scope)).map(lambda _: {} if retain else {"generate_materialx_network": True}) if read("export_materials") and (preview or retain) else Ok({})
            )
            return changes.bind(lambda settings: run(layer, settings)).bind(lambda _: accumulated(projections)).bind(lambda _: publish())

    return committed(destination, staged).map(lambda _: path)


def usd_imported(path: Path, identity: Identity, /, *, scene: bpy.types.Scene, view_layer: bpy.types.ViewLayer, materialx: bool = True, **params: Setting) -> Outcome[UsdImport]:
    """Import a stage and report which materials reached editable OpenPBR or native fallback."""
    operator = bpy.ops.wm.usd_import
    materials: dict[str, Faults | None] = {}

    def run() -> Outcome[UsdImport]:
        return called(operator, {**params, "filepath": str(path)}, override=Some(bpy.context.temp_override(scene=scene, view_layer=view_layer))).map(
            lambda _: UsdImport(
                path=path,
                editable=tuple(sorted(prim for prim, fault in materials.items() if fault is None)),
                fallbacks=MappingProxyType({prim: fault for prim, fault in sorted(materials.items()) if fault is not None}),
            )
        )

    if not materialx or not params.get("import_materials", True):
        return run()
    try:
        hooks = import_module("rasm.materials.exchange.imports.usd_hook")
    except ImportError as error:
        return Error(Fault.of(HostReason.REQUIRED, error.name, error))
    with ExitStack() as scope:
        return (
            attempt(path, hooks.import_hook, identity, scene=scene, copy_textures=params.get("import_textures_mode") != "IMPORT_NONE", report=materials.__setitem__)
            .bind(lambda kind: entered(identity, scope, (kind,)))
            .bind(lambda _: run())
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["UsdImport", "UsdShading", "usd_imported", "write_stage"]
