"""Render engines an add-on declares."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager, ExitStack
from types import MappingProxyType
from typing import TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.registration.classes import Interface
from rasm.addons.registration.declarations import Declarations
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
    pass_builder: Option[Callable[[bpy.types.Scene, bpy.types.ViewLayer], tuple[EnginePass, ...]]] = NOTHING
    update: Option[Callable[[bpy.types.RenderEngine, bpy.types.BlendData | None, bpy.types.Depsgraph | None], Outcome[None]]] = NOTHING
    render_frame_finish: Option[Callable[[bpy.types.RenderEngine], Outcome[None]]] = NOTHING
    view_update: Option[Callable[[bpy.types.RenderEngine, bpy.types.Context, bpy.types.Depsgraph], Outcome[None]]] = NOTHING
    view_draw: Option[Callable[[bpy.types.RenderEngine, bpy.types.Context, bpy.types.Depsgraph], Outcome[None]]] = NOTHING
    bake: Option[Callable[[bpy.types.RenderEngine, bpy.types.Depsgraph, bpy.types.Object, "rna_enums.BakePassTypeItems", int, int, int], Outcome[None]]] = NOTHING
    compat_engines: frozenset[str] = frozenset()

    def built(self, addon: Addon) -> type[bpy.types.RenderEngine]:
        """Builds `RenderEngine` subclass from callback bodies."""

        def update_render_passes(engine: bpy.types.RenderEngine, scene: bpy.types.Scene, renderlayer: bpy.types.ViewLayer) -> None:
            """Registers Combined, then engine passes."""
            register_passes(engine, scene, renderlayer, (COLOR_PASS, *self.passes, *self.pass_builder.map(lambda build: build(scene, renderlayer)).default_value(())))

        def render(engine: bpy.types.RenderEngine, depsgraph: bpy.types.Depsgraph) -> None:
            layer = depsgraph.view_layer
            missing: Outcome[None] = Error(Fault.of(Reason.ABSENT, depsgraph, member=bpy.types.ViewLayer))
            report_faults(engine, missing if layer is None else write_tiles(engine, layer.name, self.render(engine, depsgraph)))

        def update(engine: bpy.types.RenderEngine, data: bpy.types.BlendData | None, depsgraph: bpy.types.Depsgraph | None) -> None:
            seq.iter(lambda body: report_faults(engine, body(engine, data, depsgraph)))(self.update.to_list())

        def render_frame_finish(engine: bpy.types.RenderEngine) -> None:
            seq.iter(lambda body: report_faults(engine, body(engine)))(self.render_frame_finish.to_list())

        def view_update(engine: bpy.types.RenderEngine, context: bpy.types.Context, depsgraph: bpy.types.Depsgraph) -> None:
            """Runs viewport update, logging faults."""
            seq.iter(lambda body: addon.log.faults(body(engine, context, depsgraph)))(self.view_update.to_list())

        def view_draw(engine: bpy.types.RenderEngine, context: bpy.types.Context, depsgraph: bpy.types.Depsgraph) -> None:
            """Draws under scene display space shader, unbinding it after, logging faults."""
            with ExitStack() as scope:
                engine.bind_display_space_shader(depsgraph.scene)
                scope.callback(engine.unbind_display_space_shader)
                seq.iter(lambda body: addon.log.faults(body(engine, context, depsgraph)))(self.view_draw.to_list())

        def bake(engine: bpy.types.RenderEngine, depsgraph: bpy.types.Depsgraph, target: bpy.types.Object, pass_type: "rna_enums.BakePassTypeItems", pass_filter: int, width: int, height: int) -> None:
            seq.iter(lambda body: report_faults(engine, body(engine, depsgraph, target, pass_type, pass_filter, width, height)))(self.bake.to_list())

        name = addon.name(bpy.types.RenderEngine, self.key)
        callbacks = (
            (True, render),
            (True, update_render_passes),
            (self.update.is_some(), update),
            (self.render_frame_finish.is_some(), render_frame_finish),
            (self.view_update.is_some(), view_update),
            (self.view_draw.is_some(), view_draw),
            (self.bake.is_some(), bake),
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Engine"]
