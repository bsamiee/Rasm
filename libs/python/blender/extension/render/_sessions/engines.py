"""Render engines from native callbacks, replayed multilayer passes, and sample settings."""

from collections import defaultdict
from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager, ExitStack
from functools import partial
from itertools import accumulate, islice, takewhile
from types import MappingProxyType
from typing import ClassVar, Final, Literal, Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.imaging.files.multilayer import Layer, Multilayer
from rasm.records import accumulated, Fault, Outcome, Reason

from ...data._lifecycle.identity import Identity, Key
from ...data._lifecycle.registration import Acquisitions, entered, Tier
from ...data._lifecycle.reports import rendered
from ...data._rna.descriptors import Descriptor
from ...data._rna.paths import Native, struct_at
from .._outputs.framing import Framing, RenderRegion
from .._outputs.results import COMBINED

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [CONSTANTS] ------------------------------------------------------------------------

ENGINE_SAMPLES: Final = MappingProxyType({
    "BLENDER_EEVEE": (("eevee", "taa_render_samples"), ("eevee", "taa_samples")),
    "BLENDER_WORKBENCH": (("display", "render_aa"), ("display", "viewport_aa")),
    "CYCLES": (("cycles", "samples"), ("cycles", "preview_samples")),
})

# --- [MODELS] ---------------------------------------------------------------------------


class _EnginePass(msgspec.Struct, frozen=True, kw_only=True):
    """Render pass with channel count from `chanid` length."""

    name: str
    chanid: str

    @property
    def kind(self) -> Literal["VALUE", "VECTOR", "COLOR"]:
        """Registered pass type: one channel a value, RGB or RGBA a color, others a vector."""
        return "VALUE" if len(self.chanid) == 1 else "COLOR" if self.chanid.upper() in {"RGB", "RGBA"} else "VECTOR"


class Tile(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Result rectangle at bottom-left offset in one view, the host's view name (empty for a single-view render), pass planes top row first."""

    x: int
    y: int
    planes: tuple[tuple[_EnginePass, NDArray[numpy.float32]], *tuple[tuple[_EnginePass, NDArray[numpy.float32]], ...]]
    view: str
    stamps: tuple[tuple[str, str], ...] = ()

    @classmethod
    def replayed(cls, file: Multilayer, scene: bpy.types.Scene, /) -> Outcome[Mapping[str, tuple[Self, ...]]]:
        """Returns the tiles of each scene view layer a saved multilayer render holds, one per view, under the first part's header stamps.

        Planes a file holds at the whole canvas of a border render are cropped to the border window the engine writes.
        """
        names = tuple(sorted((layer.name for layer in scene.view_layers), key=len, reverse=True))
        framing = Framing.of(scene.render)
        (width, height), window = framing.bounds
        stamps = tuple((attribute.name, value) for part in islice(file.parts.values(), 1) for attribute in part.extra_attribs if isinstance(value := attribute.value, str))

        def cropped(values: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
            bordered = isinstance(framing.extent, RenderRegion) and values.shape[:2] == (height, width)
            return numpy.ascontiguousarray(values[window.ybegin : window.yend, window.xbegin : window.xend] if bordered else values)

        def plane(owner: str, layer: Layer) -> Outcome[tuple[str, str, _EnginePass, NDArray[numpy.float32]]]:
            name = layer.name[len(owner) + 1 :]
            known = {held.name: tuple(held.chanid) for held in (Engine.combined, Engine.vector, Engine.uv)}.get(name, layer.channels)
            declared = _EnginePass(name=name, chanid="".join(known))
            return file.plane(layer, known).map(lambda values: (owner, file.parts[layer.part].get_string_attribute("view"), declared, cropped(values)))

        def grouped(planes: tuple[tuple[str, str, _EnginePass, NDArray[numpy.float32]], ...]) -> Mapping[str, tuple[Self, ...]]:
            held: defaultdict[str, defaultdict[str, list[tuple[_EnginePass, NDArray[numpy.float32]]]]] = defaultdict(lambda: defaultdict(list))
            seq.iter(lambda row: held[row[0]][row[1]].append((row[2], row[3])))(planes)
            return {owner: tuple(cls(x=0, y=0, planes=(found[0], *found[1:]), view=view, stamps=stamps) for view, found in views.items()) for owner, views in held.items()}

        return accumulated(plane(owner, layer) for layer in file.layers for owner in option.of_optional(next((name for name in names if layer.name.startswith(f"{name}.")), None)).to_list()).map(
            grouped
        )


class Engine(msgspec.Struct, frozen=True, kw_only=True):
    """Render engine with explicit native flag overrides and callbacks, labeled by its key."""

    # --- [STATE]

    combined: ClassVar[_EnginePass] = _EnginePass(name=COMBINED, chanid="RGBA")
    vector: ClassVar[_EnginePass] = _EnginePass(name="Vector", chanid="XYZW")
    uv: ClassVar[_EnginePass] = _EnginePass(name="UV", chanid="UVA")
    key: Key
    render: Callable[[bpy.types.Scene, bpy.types.ViewLayer], Iterable[Outcome[Tile]]]
    flags: Mapping[bpy.types.BoolProperty, bool] = MappingProxyType({})
    passes: tuple[_EnginePass, ...] = ()
    pass_builder: Option[Callable[[bpy.types.Scene, bpy.types.ViewLayer], tuple[_EnginePass, ...]]] = NOTHING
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
                def wrote(tile: Tile) -> Outcome[int]:
                    seq.iter(lambda field: final.stamp_data_add_field(field[0], field[1]))(tile.stamps)
                    height, width = tile.planes[0][1].shape[:2]
                    match engine.begin_result(tile.x, tile.y, width, height, layer=layer, view=tile.view):
                        case None:
                            return Error(absent)
                        case result:
                            with ExitStack() as scope:
                                scope.callback(lambda: engine.end_result(result, cancel=engine.test_break()))
                                return accumulated(
                                    Error(Fault.of(Reason.ABSENT, result, member=pass_.name))
                                    if found is None
                                    else catch(found.rect.foreach_set, exception=TypeError)(plane[-result.resolution_y :, : result.resolution_x][::-1].ravel()).map_error(
                                        partial(Fault.of, Reason.INVALID, pass_.name)
                                    )
                                    for pass_, plane in tile.planes
                                    for found in (result.layers[0].passes.find_by_name(pass_.name, tile.view),)
                                ).map(lambda _: result.resolution_x * result.resolution_y)

                def advanced(area: Outcome[int], answer: Outcome[Tile]) -> Outcome[int]:
                    def reported(total: int) -> int:
                        engine.update_progress(total / (engine.resolution_x * engine.resolution_y))
                        return total

                    return area.bind(lambda prior: answer.bind(wrote).map(lambda covered: reported(prior + covered)))

                totals: Iterable[Outcome[int]] = accumulate(takewhile(lambda _: not engine.test_break(), tiles), advanced, initial=Ok(0))
                return next((outcome.error for outcome in totals if isinstance(outcome, Error)), ())

            return option.of_optional(engine.get_result()).map(scanned).default_value(absent)

        def update_render_passes(engine: bpy.types.RenderEngine, scene: bpy.types.Scene, renderlayer: bpy.types.ViewLayer) -> None:
            """Registers Combined, then engine passes."""
            seq.iter(lambda pass_: engine.register_pass(scene, renderlayer, pass_.name, len(pass_.chanid), pass_.chanid, pass_.kind))((
                self.combined,
                *self.passes,
                *self.pass_builder.map(lambda build: build(scene, renderlayer)).default_value(()),
            ))

        def render(engine: bpy.types.RenderEngine, depsgraph: bpy.types.Depsgraph) -> None:
            """Writes body tiles into the render depsgraph's view layer, reporting each fault at ERROR level."""
            scene, layer = depsgraph.scene, depsgraph.view_layer
            failed = (
                write_tiles(engine, layer.name, self.render(scene, layer))
                if isinstance(scene, bpy.types.Scene) and isinstance(layer, bpy.types.ViewLayer)
                else Fault.of(Reason.ABSENT, depsgraph, member=bpy.types.ViewLayer)
            )
            seq.iter(lambda item: engine.report({"ERROR"}, item[1]))(rendered(failed))

        def view_update(engine: bpy.types.RenderEngine, context: bpy.types.Context, depsgraph: bpy.types.Depsgraph) -> None:
            """Runs viewport update, logging faults."""
            seq.iter(lambda body: identity.reports.faulted(body(engine, context, depsgraph)))(self.view_update.to_list())

        def view_draw(engine: bpy.types.RenderEngine, context: bpy.types.Context, depsgraph: bpy.types.Depsgraph) -> None:
            """Draws under scene display space shader, unbinding it after, logging faults."""
            with ExitStack() as scope:
                engine.bind_display_space_shader(depsgraph.scene)
                scope.callback(engine.unbind_display_space_shader)
                seq.iter(lambda body: identity.reports.faulted(body(engine, context, depsgraph)))(self.view_draw.to_list())

        def bake(engine: bpy.types.RenderEngine, depsgraph: bpy.types.Depsgraph, target: bpy.types.Object, pass_type: "rna_enums.BakePassTypeItems", pass_filter: int, width: int, height: int) -> None:
            """Runs native bake body and reports its faults."""
            seq.iter(
                lambda body: seq.iter(lambda item: engine.report({"ERROR"}, item[1]))(body(engine, depsgraph, target, pass_type, pass_filter, width, height).swap().map(rendered).default_value(()))
            )(self.bake.to_list())

        name = identity.name(bpy.types.RenderEngine, self.key)
        namespace: dict[str, object] = {
            "__module__": identity.package,
            "bl_idname": name,
            "bl_label": bpy.path.display_name(self.key),
            **{prop.identifier: value for prop, value in self.flags.items()},
            "update_render_passes": update_render_passes,
            "render": render,
            **({"view_update": view_update} if self.view_update.is_some() else {}),
            **({"view_draw": view_draw} if self.view_draw.is_some() else {}),
            **({"bake": bake} if self.bake.is_some() else {}),
        }
        return type(name, (bpy.types.RenderEngine,), namespace)

    # --- [REGISTRATION]

    @classmethod
    @contextmanager
    def replayed(cls, identity: Identity, key: Key, tiles: Callable[[bpy.types.Scene, bpy.types.ViewLayer], tuple[Tile, ...]]) -> Generator[Outcome[str]]:
        """Registers a postprocess engine writing the tiles the caller holds for each rendered scene and view layer until scope exit."""

        def passes(scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> tuple[_EnginePass, ...]:
            return tuple({held.name: held for tile in tiles(scene, layer) for held, _ in tile.planes if held.name != cls.combined.name}.values())

        replay = cls(key=key, render=lambda scene, layer: map(Ok, tiles(scene, layer)), pass_builder=Some(passes)).built(identity)
        with ExitStack() as scope:
            yield entered(identity, scope, (replay,)).map(lambda _: replay.bl_idname)

    @contextmanager
    def joined(self, name: str) -> Generator[Outcome[None]]:
        """Adds engine to `COMPAT_ENGINES` sets holding a `compat_engines` name until scope exit."""
        with ExitStack() as scope:

            def joined(panel: type[bpy.types.Panel]) -> None:
                match getattr(panel, "COMPAT_ENGINES", None):
                    case set(engines) if self.compat_engines.intersection(engines) and name not in engines:
                        engines.add(name)
                        scope.callback(engines.discard, name)
                    case _:
                        pass

            seq.iter(joined)(bpy.types.Panel.__subclasses__() if self.compat_engines else ())
            yield Ok(None)

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Acquires engine class, then `COMPAT_ENGINES` memberships."""
        engine = self.built(identity)
        return engine, (Tier.INTERFACE, self.joined(engine.bl_idname))


# --- [OPERATIONS] -----------------------------------------------------------------------


def samples(scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Option[int]:
    """Returns a layer's sample override, else the render samples of the scene's engine read from its own settings alone, `Nothing` for an engine stating none.

    Args:
        scene: Scene whose engine settings hold the render samples.
        layer: View layer whose nonzero `samples` overrides the engine's.

    Returns:
        Positive sample count, an enum member counting by its item's host value.
    """

    def counted(descriptor: Descriptor[bpy.types.Property], owner: Native) -> Option[int]:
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

__all__ = ["ENGINE_SAMPLES", "Engine", "Tile", "samples"]
