"""Finished passes handed to Blender in place of a render, tile by tile."""

from collections.abc import Callable, Collection, Generator, Iterable, Iterator, Mapping
from contextlib import contextmanager, ExitStack
from functools import partial
from itertools import accumulate, groupby, starmap
from types import MappingProxyType
from typing import Final, Literal

import bpy
from expression import Error, Ok
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO

from rasm.datablocks.errors import BlenderReason, report
from rasm.datablocks.rna.writes import write
from rasm.rasters.files.buffers import rgba
from rasm.rasters.files.multilayer import Layer, Multilayer
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
from rasm.render.capture.frames import COMBINED, combined_channels

# --- [TYPES] ----------------------------------------------------------------------------


class EnginePass(msgspec.Struct, frozen=True, kw_only=True):
    """Render pass with channel count from `chanid` length."""

    name: str
    chanid: str
    socket_type: Literal["VALUE", "VECTOR", "COLOR"] | None = None

    @property
    def kind(self) -> Literal["VALUE", "VECTOR", "COLOR"]:
        """Registered pass type: one channel a value, RGB or RGBA a color, others a vector."""
        return self.socket_type or ("VALUE" if len(self.chanid) == 1 else "COLOR" if self.chanid.upper() in {"RGB", "RGBA"} else "VECTOR")


COLOR_PASS: Final = EnginePass(name=COMBINED, chanid="RGBA")
MOTION_PASS: Final = EnginePass(name="Vector", chanid="XYZW")
UV_PASS: Final = EnginePass(name="UV", chanid="UVA")


class Tile(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Rectangle of finished passes in one camera view, placed from the bottom left of the rendered area, each plane its top row first."""

    x: int = 0
    y: int = 0
    planes: tuple[tuple[EnginePass, NDArray[numpy.float32]], ...]
    view: str = ""


class LayerPasses(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Finished passes of one view layer, and the metadata its render takes over.

    `tiles` decodes the passes of the names it is given, one tile at a time as they are asked for.
    """

    passes: tuple[EnginePass, ...]
    tiles: Callable[[Collection[str]], Iterable[Outcome[Tile]]]
    metadata: tuple[tuple[str, str], ...] = ()

    @property
    def names(self) -> tuple[str, ...]:
        """Names of the passes."""
        return tuple(held.name for held in self.passes)

    def whole(self, names: Collection[str], size: tuple[int, int], /) -> Outcome[Mapping[str, Tile]]:
        """Joins the tiles of some passes into one per camera view, `size` pixels wide and high."""
        width, height = size
        joined: dict[str, dict[EnginePass, NDArray[numpy.float32]]] = {}

        def placed(tile: Tile) -> None:
            planes = joined.setdefault(tile.view, {})
            for held, values in tile.planes:
                rows, columns, channels = values.shape
                plane = planes[held] if held in planes else planes.setdefault(held, numpy.zeros((height, width, channels), numpy.float32))
                plane[height - tile.y - rows : height - tile.y, tile.x : tile.x + columns] = values

        return completed(tile.map(placed) for tile in self.tiles(names)).map(lambda _: {view: Tile(view=view, planes=tuple(planes.items())) for view, planes in joined.items()})


type ScenePasses = Mapping[str, LayerPasses]
type PassSource = Callable[[bpy.types.Scene, int], Outcome[ScenePasses]]


class StoredTile(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Multilayer file holding one tile of a frame, the part of its pixels that belongs to the tile where not all do, and its camera view where the file names none."""

    file: Multilayer
    x: int = 0
    y: int = 0
    window: OpenImageIO.ROI | None = None
    view: str | None = None

    def held(self, names: Iterable[str], /) -> Mapping[str, tuple["_StoredPass", ...]]:
        """Returns the passes the file holds of each view layer, in the order of its headers."""
        ordered = sorted(names, key=len, reverse=True)
        channels = {held.name: tuple(held.chanid) for held in (MOTION_PASS, UV_PASS)}

        def read(layer: Layer, owner: str) -> _StoredPass:
            name = layer.name.removeprefix(f"{owner}.")
            known = combined_channels(layer.channels) if name == COMBINED else channels.get(name, layer.channels)
            view = self.file.parts[layer.part].get_string_attribute("view") if self.view is None else self.view
            return _StoredPass(view=view, layer=layer, channels=known, engine_pass=COLOR_PASS if name == COMBINED else EnginePass(name=name, chanid="".join(known)))

        found = (
            (owner, read(layer, owner))
            for layer in self.file.layers
            for owner in ordered
            if layer.name.startswith(f"{owner}.") and owner == next(name for name in ordered if layer.name.startswith(f"{name}."))
        )
        return {owner: tuple(held for _, held in group) for owner, group in groupby(sorted(found, key=lambda pair: pair[0]), key=lambda pair: pair[0])}

    def decoded(self, passes: tuple["_StoredPass", ...], /) -> Iterator[Outcome[Tile]]:
        """Decodes passes of one view layer, one tile per camera view."""

        def cropped(plane: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
            window = self.window
            return plane if window is None else numpy.ascontiguousarray(plane[window.ybegin : window.yend, window.xbegin : window.xend])

        def tile(view: str, held: tuple["_StoredPass", ...]) -> Outcome[Tile]:
            return self.file.planes((item.layer, item.channels) for item in held).map(
                lambda planes: Tile(
                    x=self.x, y=self.y, view=view, planes=tuple((item.engine_pass, cropped(rgba(plane) if item.engine_pass == COLOR_PASS else plane)) for item, plane in zip(held, planes, strict=True))
                )
            )

        return (tile(view, tuple(group)) for view, group in groupby(sorted(passes, key=lambda item: item.view), key=lambda item: item.view))


class _StoredPass(msgspec.Struct, frozen=True, kw_only=True):
    view: str
    layer: Layer
    channels: tuple[str, ...]
    engine_pass: EnginePass


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SOURCES]


def stored_layers(names: Iterable[str], tiles: tuple[StoredTile, ...], /) -> ScenePasses:
    """Returns the passes of each named view layer over the tiles of one frame, reading the headers alone."""
    inventories = tuple((tile, tile.held(names)) for tile in tiles)
    first, held = inventories[0]
    metadata = tuple((field.name, field.value) for field in first.file.parts[0].extra_attribs if isinstance(field.value, str))

    def decoded(name: str, wanted: Collection[str]) -> Iterator[Outcome[Tile]]:
        return (answer for tile, found in inventories for answer in tile.decoded(tuple(item for item in found.get(name, ()) if item.engine_pass.name in wanted)))

    return MappingProxyType({
        name: LayerPasses(passes=tuple({item.engine_pass.name: item.engine_pass for item in passes}.values()), tiles=partial(decoded, name), metadata=metadata) for name, passes in held.items()
    })


# --- [ENGINE]


@contextmanager
def replaying(namespace: str, passes: Callable[[bpy.types.Scene, str], Outcome[LayerPasses | None]], /) -> Generator[Outcome[str]]:
    """Registers an engine for the scope that answers a render with finished passes, `None` for a view layer that has none, and yields its identifier."""

    def held(scene: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Outcome[LayerPasses]:
        return passes(scene, layer.name).map(lambda found: found or LayerPasses(passes=(), tiles=lambda _: ()))

    def update_render_passes(engine: bpy.types.RenderEngine, scene: bpy.types.Scene, renderlayer: bpy.types.ViewLayer) -> None:
        offered = held(scene, renderlayer).map(lambda found: found.passes).default_value(())
        register_passes(engine, scene, renderlayer, (COLOR_PASS, *(item for item in offered if item != COLOR_PASS)))

    def render(engine: bpy.types.RenderEngine, depsgraph: bpy.types.Depsgraph) -> None:
        match depsgraph.scene, depsgraph.view_layer:
            case bpy.types.Scene() as scene, bpy.types.ViewLayer(name=name) as layer:
                report_faults(engine, held(scene, layer).bind(lambda found: write_tiles(engine, name, found.tiles(found.names), metadata=found.metadata)))
            case _:
                report_faults(engine, Error(Fault.of(Reason.ABSENT, depsgraph, member=bpy.types.ViewLayer)))

    identifier = f"{namespace}_stored_passes"
    kind = type(identifier, (bpy.types.RenderEngine,), {"bl_idname": identifier, "bl_label": "Stored Passes", "update_render_passes": update_render_passes, "render": render})
    with ExitStack() as scope:
        registered = catch(bpy.utils.register_class, exception=(RuntimeError, ValueError))(kind).map_error(partial(Fault.of, BlenderReason.REFUSED, kind))
        seq.iter(lambda _: scope.callback(bpy.utils.unregister_class, kind))(registered.to_list())
        yield registered.map(lambda _: identifier)


def engined[T](sources: tuple[bpy.types.Scene, ...], engine: str, body: Callable[[], Outcome[T]]) -> Outcome[T]:
    """Runs body with every source rendering through `engine`, each source's own engine restored after on every path."""
    held = tuple((source.render, source.render.engine) for source in sources)
    try:
        answer = accumulated(write(render, {"engine": engine}) for render, _ in held).bind(lambda _: body())
    finally:
        restored = accumulated(write(render, {"engine": prior}) for render, prior in held)
    return combined(answer, restored).map(lambda first, _: first)


# --- [RESULTS]


def register_passes(engine: bpy.types.RenderEngine, scene: bpy.types.Scene, layer: bpy.types.ViewLayer, passes: Iterable[EnginePass], /) -> None:
    """Announces the passes an engine delivers for a view layer."""
    seq.iter(lambda held: engine.register_pass(scene, layer, held.name, len(held.chanid), held.chanid, held.kind))(passes)


def report_faults(engine: bpy.types.RenderEngine, result: Outcome[object], /) -> None:
    """Reports what an engine refused, which ends the render."""
    seq.iter(lambda item: engine.report({item[0]}, item[1]))(tuple(map(report, result.swap().default_value(()))))


def write_tiles(engine: bpy.types.RenderEngine, layer: str, tiles: Iterable[Outcome[Tile]], /, *, metadata: Iterable[tuple[str, str]] = ()) -> Outcome[None]:
    """Writes tiles into the engine's result until they end, one is refused or the render is canceled."""
    canvas = engine.get_result()
    if canvas is None:
        return Error(Fault.of(Reason.ABSENT, engine, member=bpy.types.RenderResult))
    area = max(1, canvas.resolution_x * canvas.resolution_y * len(canvas.views))

    def advance(progress: Outcome[int], tile: Outcome[Tile]) -> Outcome[int]:
        def publish(total: int, covered: int) -> int:
            engine.update_progress(min((total + covered) / area, 1.0))
            return total + covered

        return progress.bind(lambda total: tile.bind(partial(write_tile, engine, canvas, layer)).map(partial(publish, total)))

    pending = (tile for _, tile in zip(iter(engine.test_break, True), tiles, strict=False))
    initial: Outcome[int] = Ok(0)
    totals: Iterable[Outcome[int]] = accumulate(pending, advance, initial=initial)
    written = next((outcome for outcome in totals if outcome.is_error()), initial)
    seq.iter(lambda field: canvas.stamp_data_add_field(*field))(metadata)
    return written.map(lambda _: None)


def write_tile(engine: bpy.types.RenderEngine, canvas: bpy.types.RenderResult, layer: str, tile: Tile, /) -> Outcome[int]:
    """Writes the part of a tile inside the canvas and answers how many pixels that is."""
    rows, columns = tile.planes[0][1].shape[:2]
    x, y = max(tile.x, 0), max(tile.y, 0)
    width, height = min(tile.x + columns, canvas.resolution_x) - x, min(tile.y + rows, canvas.resolution_y) - y
    if min(width, height) <= 0:
        return Ok(0)
    result = engine.begin_result(x, y, width, height, layer=layer, view=tile.view)
    if result is None:
        return Error(Fault.of(Reason.ABSENT, engine, member=bpy.types.RenderResult))
    with ExitStack() as release:
        release.callback(engine.end_result, result, cancel=True)
        width, height = result.resolution_x, result.resolution_y
        left, top = x - tile.x, rows - (y - tile.y)
        passes = result.layers[0].passes

        def filled(held: EnginePass, plane: NDArray[numpy.float32]) -> Outcome[None]:
            found = passes.find_by_name(held.name, tile.view)
            return (
                Error(Fault.of(Reason.ABSENT, result, member=held.name))
                if found is None
                else catch(found.rect.foreach_set, exception=TypeError)(memoryview(plane[top - height : top, left : left + width][::-1].ravel())).map_error(
                    partial(Fault.of, Reason.INVALID, held.name)
                )
            )

        def publish(_: tuple[None, ...]) -> int:
            cancelled = engine.test_break()
            release.pop_all()
            engine.end_result(result, cancel=cancelled)
            return 0 if cancelled else width * height

        return accumulated(starmap(filled, tile.planes)).map(publish)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["COLOR_PASS", "MOTION_PASS", "UV_PASS", "EnginePass", "LayerPasses", "PassSource", "ScenePasses", "Tile", "engined", "register_passes", "replaying", "report_faults", "write_tiles"]
