"""Render engines an add-on declares, and the setting each engine counts its samples in."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager, ExitStack
from types import MappingProxyType
from typing import Final, TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.registration.classes import Interface, native_class
from rasm.addons.registration.declarations import Declarations
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import RnaOwner, struct_at
from rasm.records.faults import Outcome, present
from rasm.records.fields import Identifier
from rasm.records.names import label
from rasm.render.execution.replay import EnginePass, register_passes, report_faults, Tile, write_tiles

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

ENGINE_SAMPLES: Final = MappingProxyType({
    "BLENDER_EEVEE": ("eevee.taa_render_samples", "eevee.taa_samples"),
    "BLENDER_WORKBENCH": ("display.render_aa", "display.viewport_aa"),
    "CYCLES": ("cycles.samples", "cycles.preview_samples"),
})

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
            passes = self.passes if self.pass_builder is None else (*self.passes, *self.pass_builder(scene, renderlayer))
            register_passes(engine, scene, renderlayer, passes)

        def render(engine: bpy.types.RenderEngine, depsgraph: bpy.types.Depsgraph) -> None:
            available = present(depsgraph, bpy.types.ViewLayer, depsgraph.view_layer)
            report_faults(engine, available.bind(lambda layer: write_tiles(engine, layer.name, self.render(engine, depsgraph))))

        def view_draw(engine: bpy.types.RenderEngine, context: bpy.types.Context, depsgraph: bpy.types.Depsgraph) -> None:
            """Draws under scene display space shader, unbinding it after, logging faults."""
            with ExitStack() as scope:
                engine.bind_display_space_shader(depsgraph.scene)
                scope.callback(engine.unbind_display_space_shader)
                if self.view_draw is not None:
                    addon.log.faults(self.view_draw(engine, context, depsgraph))

        update, finish, view, bake = self.update, self.render_frame_finish, self.view_update, self.bake
        return native_class(
            bpy.types.RenderEngine,
            addon.name(bpy.types.RenderEngine, self.key),
            __module__=addon.package,
            bl_label=label(self.key),
            render=render,
            update_render_passes=update_render_passes,
            update=None if update is None else lambda engine, data, depsgraph: report_faults(engine, update(engine, data, depsgraph)),
            render_frame_finish=None if finish is None else lambda engine: report_faults(engine, finish(engine)),
            view_update=None if view is None else lambda engine, context, depsgraph: addon.log.faults(view(engine, context, depsgraph)),
            view_draw=None if self.view_draw is None else view_draw,
            bake=None
            if bake is None
            else lambda engine, depsgraph, target, pass_type, pass_filter, width, height: report_faults(engine, bake(engine, depsgraph, target, pass_type, pass_filter, width, height)),
            **{prop.identifier: value for prop, value in self.flags.items()},
        )

    @contextmanager
    def joined(self, name: str) -> Generator[Outcome[None]]:
        """Adds engine to `COMPAT_ENGINES` sets holding a `compat_engines` name until scope exit."""
        with ExitStack() as scope:
            for panel in bpy.types.Panel.__subclasses__() if self.compat_engines else ():
                engines = getattr(panel, "COMPAT_ENGINES", None)
                if isinstance(engines, set) and not self.compat_engines.isdisjoint(engines) and name not in engines:
                    engines.add(name)
                    scope.callback(engines.discard, name)
            yield Ok(None)

    def declarations(self, addon: Addon, /) -> Declarations:
        """Acquires engine class, then `COMPAT_ENGINES` memberships."""
        engine = self.built(addon)
        return engine, Interface(lambda: self.joined(engine.bl_idname))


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
        if layer.samples > 0
        else option
        .of_optional(ENGINE_SAMPLES.get(scene.render.engine))
        .bind(lambda paths: Descriptor.resolve(bpy.types.Scene, paths[0], bpy.types.Property).to_option())
        .bind(lambda descriptor: struct_at(scene, descriptor.owner).bind(lambda owner: counted(descriptor, owner)))
        .filter(lambda count: count > 0)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Engine"]
