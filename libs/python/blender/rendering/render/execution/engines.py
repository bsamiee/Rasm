"""Render engines an add-on declares, and the setting each engine counts its samples in."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager, ExitStack
from types import MappingProxyType
from typing import Final, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.registration.classes import Interface
from rasm.addons.registration.declarations import Declarations
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import RnaOwner, struct_at
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.names import label
from rasm.render.execution.replay import COLOR_PASS, EnginePass, register_passes, report_faults, Tile, write_tiles

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


# --- [TYPES] ----------------------------------------------------------------------------


class Engine(msgspec.Struct, frozen=True, kw_only=True):
    """Render engine with explicit native flag overrides and callbacks, labeled by its key."""

    key: Identifier
    render: Callable[[bpy.types.RenderEngine, bpy.types.Depsgraph], Iterable[Outcome[Tile]]]
    flags: Mapping[bpy.types.BoolProperty, bool] = MappingProxyType({})
    passes: tuple[EnginePass, ...] = ()
    pass_builder: Callable[[bpy.types.Scene, bpy.types.ViewLayer], tuple[EnginePass, ...]] | None = None
    update: Callable[[bpy.types.RenderEngine, bpy.types.BlendData | None, bpy.types.Depsgraph | None], Outcome[None]] | None = None
    render_frame_finish: Callable[[bpy.types.RenderEngine], Outcome[None]] | None = None
    view_update: Callable[[bpy.types.RenderEngine, bpy.types.Context, bpy.types.Depsgraph], Outcome[None]] | None = None
    view_draw: Callable[[bpy.types.RenderEngine, bpy.types.Context, bpy.types.Depsgraph], Outcome[None]] | None = None
    bake: Callable[[bpy.types.RenderEngine, bpy.types.Depsgraph, bpy.types.Object, "rna_enums.BakePassTypeItems", int, int, int], Outcome[None]] | None = None
    compat_engines: frozenset[str] = frozenset()

    def built(self, addon: Addon) -> type[bpy.types.RenderEngine]:
        """Builds `RenderEngine` subclass from callback bodies."""

        def update_render_passes(engine: bpy.types.RenderEngine, scene: bpy.types.Scene, renderlayer: bpy.types.ViewLayer) -> None:
            """Registers Combined, then engine passes."""
            register_passes(engine, scene, renderlayer, (COLOR_PASS, *self.passes, *(() if self.pass_builder is None else self.pass_builder(scene, renderlayer))))

        def render(engine: bpy.types.RenderEngine, depsgraph: bpy.types.Depsgraph) -> None:
            layer = depsgraph.view_layer
            missing: Outcome[None] = Error(Fault.of(Reason.ABSENT, depsgraph, member=bpy.types.ViewLayer))
            report_faults(engine, missing if layer is None else write_tiles(engine, layer.name, self.render(engine, depsgraph)))

        def update(engine: bpy.types.RenderEngine, data: bpy.types.BlendData | None, depsgraph: bpy.types.Depsgraph | None) -> None:
            if self.update is not None:
                report_faults(engine, self.update(engine, data, depsgraph))

        def render_frame_finish(engine: bpy.types.RenderEngine) -> None:
            if self.render_frame_finish is not None:
                report_faults(engine, self.render_frame_finish(engine))

        def view_update(engine: bpy.types.RenderEngine, context: bpy.types.Context, depsgraph: bpy.types.Depsgraph) -> None:
            """Runs viewport update, logging faults."""
            if self.view_update is not None:
                addon.log.faults(self.view_update(engine, context, depsgraph))

        def view_draw(engine: bpy.types.RenderEngine, context: bpy.types.Context, depsgraph: bpy.types.Depsgraph) -> None:
            """Draws under scene display space shader, unbinding it after, logging faults."""
            with ExitStack() as scope:
                engine.bind_display_space_shader(depsgraph.scene)
                scope.callback(engine.unbind_display_space_shader)
                if self.view_draw is not None:
                    addon.log.faults(self.view_draw(engine, context, depsgraph))

        def bake(engine: bpy.types.RenderEngine, depsgraph: bpy.types.Depsgraph, target: bpy.types.Object, pass_type: "rna_enums.BakePassTypeItems", pass_filter: int, width: int, height: int) -> None:
            if self.bake is not None:
                report_faults(engine, self.bake(engine, depsgraph, target, pass_type, pass_filter, width, height))

        name = addon.name(bpy.types.RenderEngine, self.key)
        callbacks = (
            (True, render),
            (True, update_render_passes),
            (self.update is not None, update),
            (self.render_frame_finish is not None, render_frame_finish),
            (self.view_update is not None, view_update),
            (self.view_draw is not None, view_draw),
            (self.bake is not None, bake),
        )
        namespace: dict[str, object] = {
            "__module__": addon.package,
            "bl_idname": name,
            "bl_label": label(self.key),
            **{prop.identifier: value for prop, value in self.flags.items()},
            **{callback.__name__: callback for enabled, callback in callbacks if enabled},
        }
        return type(name, (bpy.types.RenderEngine,), namespace)

    @contextmanager
    def joined(self, name: str) -> Generator[Outcome[None]]:
        """Adds engine to `COMPAT_ENGINES` sets holding a `compat_engines` name until scope exit."""
        with ExitStack() as scope:

            def join_panel(panel: type[bpy.types.Panel]) -> None:
                match getattr(panel, "COMPAT_ENGINES", None):
                    case set(engines) if self.compat_engines.intersection(engines) and name not in engines:
                        engines.add(name)
                        scope.callback(engines.discard, name)
                    case _:
                        pass

            seq.iter(join_panel)(bpy.types.Panel.__subclasses__() if self.compat_engines else ())
            yield Ok(None)

    def declarations(self, addon: Addon, /) -> Declarations:
        """Acquires engine class, then `COMPAT_ENGINES` memberships."""
        engine = self.built(addon)
        return engine, Interface(lambda: self.joined(engine.bl_idname))


# --- [VALUES] ---------------------------------------------------------------------------

ENGINE_SAMPLES: Final = MappingProxyType({
    "BLENDER_EEVEE": ("eevee.taa_render_samples", "eevee.taa_samples"),
    "BLENDER_WORKBENCH": ("display.render_aa", "display.viewport_aa"),
    "CYCLES": ("cycles.samples", "cycles.preview_samples"),
})

# --- [OPERATIONS] -----------------------------------------------------------------------


def samples(scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Option[int]:
    """Returns positive render samples, using a nonzero layer override before the engine setting."""

    def counted(descriptor: Descriptor[bpy.types.Property], owner: RnaOwner) -> Option[int]:
        match descriptor.prop, descriptor.read(owner):
            case bpy.types.EnumProperty(enum_items=items), str(identifier):
                return Some(items[identifier].value)
            case _, int(count):
                return Some(count)
            case _:
                return NOTHING

    return (
        Some(layer.samples)
        .filter(lambda count: count > 0)
        .or_else_with(
            lambda: (
                option
                .of_optional(ENGINE_SAMPLES.get(scene.render.engine))
                .bind(lambda paths: Descriptor.resolve(bpy.types.Scene, paths[0], bpy.types.Property).to_option())
                .bind(lambda descriptor: struct_at(scene, descriptor.owner).bind(lambda owner: counted(descriptor, owner)))
            )
        )
        .filter(lambda count: count > 0)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Engine"]
