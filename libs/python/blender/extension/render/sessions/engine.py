"""Native render engines and the EXR pass tiles they replay."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager, ExitStack
from functools import partial
from itertools import accumulate, groupby, islice
from types import MappingProxyType
from typing import ClassVar, Literal, Self, TYPE_CHECKING

import bpy
from expression import Error, fst, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.imaging.files.multilayer import Multilayer
from rasm.records.faults import accumulated, Fault, Outcome, paired, Reason
from rasm.records.fields import label

from ...data.lifecycle.acquisitions import Tier
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, entered
from ...data.rna.snapshots import assigned
from ...errors import rendered
from ..outputs.frames import COMBINED
from ..outputs.framing import Framing, RenderRegion

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ---------------------------------------------------------------------------


class EnginePass(msgspec.Struct, frozen=True, kw_only=True):
    """Render pass with channel count from `chanid` length."""

    name: str
    chanid: str
    socket_type: Literal["VALUE", "VECTOR", "COLOR"] | None = None

    @property
    def kind(self) -> Literal["VALUE", "VECTOR", "COLOR"]:
        """Registered pass type: one channel a value, RGB or RGBA a color, others a vector."""
        return self.socket_type or ("VALUE" if len(self.chanid) == 1 else "COLOR" if self.chanid.upper() in {"RGB", "RGBA"} else "VECTOR")


class Tile(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Result rectangle at bottom-left offset in one view, the host's view name (empty for a single-view render), pass planes top row first."""

    x: int
    y: int
    planes: tuple[tuple[EnginePass, NDArray[numpy.float32]], *tuple[tuple[EnginePass, NDArray[numpy.float32]], ...]]
    view: str
    stamps: tuple[tuple[str, str], ...] = ()

    @classmethod
    def replayed(cls, file: Multilayer, scene: bpy.types.Scene, /, *, layer_name: str | None = None, framing: Framing | None = None) -> Outcome[Mapping[str, tuple[Self, ...]]]:
        """Returns the tiles of each scene view layer a saved multilayer render holds, one per view, under the first part's header stamps.

        Planes a file holds at the whole canvas of a border render are cropped to the border window the engine writes.
        """
        names = tuple(sorted((layer.name for layer in scene.view_layers), key=len, reverse=True))
        framing = framing or Framing.of(scene.render)
        (width, height), window = framing.bounds
        stamps = tuple((attribute.name, value) for part in islice(file.parts.values(), 1) for attribute in part.extra_attribs if isinstance(value := attribute.value, str))
        channels = {held.name: tuple(held.chanid) for held in (Engine.combined, Engine.vector, Engine.uv)}

        def cropped(values: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
            bordered = isinstance(framing.extent, RenderRegion) and values.shape[:2] == (height, width)
            return numpy.ascontiguousarray(values[window.ybegin : window.yend, window.xbegin : window.xend] if bordered else values)

        selected = tuple(
            (owner, views.get_string_attribute("view"), EnginePass(name=name, chanid="".join(known)), layer, known)
            for layer in file.layers
            for owner in option.of_optional(next((name for name in names if layer.name.startswith(f"{name}.")), None)).to_list()
            if layer_name is None or owner == layer_name
            for name in (layer.name[len(owner) + 1 :],)
            for known, views in ((channels.get(name, layer.channels), file.parts[layer.part]),)
        )

        def grouped(planes: tuple[NDArray[numpy.float32], ...]) -> Mapping[str, tuple[Self, ...]]:
            ordered = sorted(((owner, view, pass_, cropped(plane)) for (owner, view, pass_, _, _), plane in zip(selected, planes, strict=True)), key=lambda row: (row[0], row[1]))
            return {
                owner: tuple(
                    cls(x=0, y=0, planes=(entries[0], *entries[1:]), view=view, stamps=stamps)
                    for view, view_rows in groupby(owner_rows, key=lambda row: row[1])
                    for entries in (tuple((row[2], row[3]) for row in view_rows),)
                    if entries
                )
                for owner, owner_rows in groupby(ordered, key=lambda row: row[0])
            }

        return file.planes((layer, known) for _, _, _, layer, known in selected).map(grouped)


class Engine(msgspec.Struct, frozen=True, kw_only=True):
    """Render engine with explicit native flag overrides and callbacks, labeled by its key."""

    # --- [STATE]

    combined: ClassVar[EnginePass] = EnginePass(name=COMBINED, chanid="RGBA")
    vector: ClassVar[EnginePass] = EnginePass(name="Vector", chanid="XYZW")
    uv: ClassVar[EnginePass] = EnginePass(name="UV", chanid="UVA")
    key: Key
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

    # --- [CALLBACKS]

    def built(self, identity: Identity) -> type[bpy.types.RenderEngine]:
        """Builds `RenderEngine` subclass from callback bodies."""

        def write_tiles(engine: bpy.types.RenderEngine, layer: str, tiles: Iterable[Outcome[Tile]]) -> tuple[Fault, ...]:
            absent = Fault.of(Reason.ABSENT, engine, member=bpy.types.RenderResult)

            def scanned(final: bpy.types.RenderResult) -> tuple[Fault, ...]:
                canvas_width, canvas_height = final.resolution_x, final.resolution_y
                area = max(1, canvas_width * canvas_height * len(final.views))
                stamps: dict[str, str] = {}

                def wrote(tile: Tile) -> Outcome[int]:
                    rows, columns = tile.planes[0][1].shape[:2]
                    x, y = max(tile.x, 0), max(tile.y, 0)
                    width, height = min(tile.x + columns, canvas_width) - x, min(tile.y + rows, canvas_height) - y
                    match width, height:
                        case w, h if w <= 0 or h <= 0:
                            return Ok(0)
                    left, bottom = x - tile.x, y - tile.y
                    match engine.begin_result(x, y, width, height, layer=layer, view=tile.view):
                        case None:
                            return Error(absent)
                        case result:
                            with ExitStack() as scope:
                                scope.callback(engine.end_result, result, cancel=True)
                                width, height = result.resolution_x, result.resolution_y
                                wrote = accumulated(
                                    Error(Fault.of(Reason.ABSENT, result, member=pass_.name))
                                    if found is None
                                    else catch(found.rect.foreach_set, exception=TypeError)(plane[rows - bottom - height : rows - bottom, left : left + width][::-1].ravel()).map_error(
                                        partial(Fault.of, Reason.INVALID, pass_.name)
                                    )
                                    for pass_, plane in tile.planes
                                    for found in (result.layers[0].passes.find_by_name(pass_.name, tile.view),)
                                )

                                def published(_: tuple[None, ...]) -> int:
                                    cancelled = engine.test_break()
                                    scope.pop_all()
                                    engine.end_result(result, cancel=cancelled)
                                    stamps.update((name, value) for name, value in tile.stamps if not cancelled and name not in stamps)
                                    return 0 if cancelled else width * height

                                return wrote.map(published)

                def advanced(progress: Outcome[int], answer: Outcome[Tile]) -> Outcome[int]:
                    def reported(total: int) -> int:
                        engine.update_progress(min(total / area, 1.0))
                        return total

                    return progress.bind(lambda prior: answer.bind(wrote).map(lambda covered: reported(prior + covered)))

                pending = (tile for _, tile in zip(iter(engine.test_break, True), tiles, strict=False))
                totals: Iterable[Outcome[int]] = accumulate(pending, advanced, initial=Ok(0))
                faults = next((outcome.error for outcome in totals if isinstance(outcome, Error)), ())
                seq.iter(lambda stamp: final.stamp_data_add_field(stamp[0], stamp[1]))(stamps.items())
                return faults

            return option.of_optional(engine.get_result()).map(scanned).default_value(absent)

        def update_render_passes(engine: bpy.types.RenderEngine, scene: bpy.types.Scene, renderlayer: bpy.types.ViewLayer) -> None:
            """Registers Combined, then engine passes."""
            seq.iter(lambda pass_: engine.register_pass(scene, renderlayer, pass_.name, len(pass_.chanid), pass_.chanid, pass_.kind))((
                self.combined,
                *self.passes,
                *self.pass_builder.map(lambda build: build(scene, renderlayer)).default_value(()),
            ))

        def render(engine: bpy.types.RenderEngine, depsgraph: bpy.types.Depsgraph) -> None:
            layer = depsgraph.view_layer
            failed = write_tiles(engine, layer.name, self.render(engine, depsgraph)) if layer is not None else Fault.of(Reason.ABSENT, depsgraph, member=bpy.types.ViewLayer)
            report(engine, failed)

        def report(engine: bpy.types.RenderEngine, faults: tuple[Fault, ...]) -> None:
            seq.iter(lambda item: engine.report({"ERROR"}, item[1]))(rendered(faults))

        def update(engine: bpy.types.RenderEngine, data: bpy.types.BlendData | None, depsgraph: bpy.types.Depsgraph | None) -> None:
            seq.iter(lambda body: report(engine, body(engine, data, depsgraph).swap().default_value(())))(self.update.to_list())

        def render_frame_finish(engine: bpy.types.RenderEngine) -> None:
            seq.iter(lambda body: report(engine, body(engine).swap().default_value(())))(self.render_frame_finish.to_list())

        def view_update(engine: bpy.types.RenderEngine, context: bpy.types.Context, depsgraph: bpy.types.Depsgraph) -> None:
            """Runs viewport update, logging faults."""
            seq.iter(lambda body: identity.telemetry.faulted(body(engine, context, depsgraph)))(self.view_update.to_list())

        def view_draw(engine: bpy.types.RenderEngine, context: bpy.types.Context, depsgraph: bpy.types.Depsgraph) -> None:
            """Draws under scene display space shader, unbinding it after, logging faults."""
            with ExitStack() as scope:
                engine.bind_display_space_shader(depsgraph.scene)
                scope.callback(engine.unbind_display_space_shader)
                seq.iter(lambda body: identity.telemetry.faulted(body(engine, context, depsgraph)))(self.view_draw.to_list())

        def bake(engine: bpy.types.RenderEngine, depsgraph: bpy.types.Depsgraph, target: bpy.types.Object, pass_type: "rna_enums.BakePassTypeItems", pass_filter: int, width: int, height: int) -> None:
            seq.iter(lambda body: report(engine, body(engine, depsgraph, target, pass_type, pass_filter, width, height).swap().default_value(())))(self.bake.to_list())

        name = identity.name(bpy.types.RenderEngine, self.key)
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
            "__module__": identity.package,
            "bl_idname": name,
            "bl_label": label(self.key),
            **{prop.identifier: value for prop, value in self.flags.items()},
            **{callback.__name__: callback for enabled, callback in callbacks if enabled},
        }
        return type(name, (bpy.types.RenderEngine,), namespace)

    # --- [REGISTRATION]

    @classmethod
    @contextmanager
    def replayed(cls, identity: Identity, key: Key, tiles: Callable[[bpy.types.Scene, bpy.types.ViewLayer], Outcome[tuple[Tile, ...]]]) -> Generator[Outcome[str]]:
        """Registers a postprocess engine writing the tiles the caller holds for each rendered scene and view layer until scope exit."""

        def passes(scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> tuple[EnginePass, ...]:
            return tuple({held.name: held for tile in tiles(scene, layer).to_option().default_value(()) for held, _ in tile.planes if held.name != cls.combined.name}.values())

        def render(_engine: bpy.types.RenderEngine, depsgraph: bpy.types.Depsgraph) -> Iterable[Outcome[Tile]]:
            match depsgraph.scene, depsgraph.view_layer:
                case bpy.types.Scene() as scene, bpy.types.ViewLayer() as layer:
                    match tiles(scene, layer):
                        case Ok(ok=held):
                            return map(Ok, held)
                        case Error(error=faults):
                            return (Error(faults),)
                case _:
                    return (Error(Fault.of(Reason.ABSENT, depsgraph, member=bpy.types.Scene)),)

        replay = cls(key=key, render=render, pass_builder=Some(passes)).built(identity)
        with ExitStack() as scope:
            yield entered(identity, scope, (replay,)).map(lambda _: replay.bl_idname)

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

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Acquires engine class, then `COMPAT_ENGINES` memberships."""
        engine = self.built(identity)
        return engine, (Tier.INTERFACE, self.joined(engine.bl_idname))


# --- [OPERATIONS] -----------------------------------------------------------------------


def engined[T](sources: tuple[bpy.types.Scene, ...], engine: str, body: Callable[[], Outcome[T]]) -> Outcome[T]:
    """Runs body with every source rendering through `engine`, each source's own engine restored after on every path."""
    held = tuple((source.render, source.render.engine) for source in sources)
    member = ("engine",)

    def restore() -> Outcome[tuple[None, ...]]:
        return accumulated(assigned(render, {member: prior}) for render, prior in held)

    with ExitStack() as rollback:
        rollback.callback(restore)
        answer = accumulated(assigned(render, {member: engine}) for render, _ in held).bind(lambda _: body())
        rollback.pop_all()
    return paired(answer, restore()).map(fst)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Engine", "EnginePass", "Tile", "engined"]
