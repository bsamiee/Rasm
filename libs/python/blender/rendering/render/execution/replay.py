"""Finished passes handed to Blender in place of a render, tile by tile."""

from collections.abc import Callable, Collection, Generator, Iterable, Iterator, Mapping
from contextlib import contextmanager, ExitStack
from contextvars import ContextVar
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

from rasm.addons.registration.classes import registered
from rasm.datablocks.errors import report
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.rasters.files.buffers import rgba
from rasm.rasters.files.multilayer import Layer, Multilayer
from rasm.records.faults import accumulated, completed, Fault, Outcome, Reason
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

    def with_color(self, pictures: Callable[[], Iterable[Outcome[Tile]]], /, *, original: EnginePass | None = None) -> "LayerPasses":
        """Replaces Combined with one whole picture per view, optionally retaining its former pixels under another pass.

        Returns:
            Passes grouped by tile, as Blender merges every pass of a rectangle at once.
        """
        kept = tuple(item for item in self.passes if item not in {COLOR_PASS, original})

        def decoded(names: Collection[str]) -> Iterable[Outcome[Tile]]:
            wanted = {item.name for item in kept if item.name in names} | ({COLOR_PASS.name} if original is not None and original.name in names else set())
            colors = pictures() if COLOR_PASS.name in names else ()
            if not wanted:
                return colors
            match accumulated(colors):
                case Error(faults):
                    return (Error(faults),)
                case Ok(views):
                    planes = {view.view: view.planes[0][1] for view in views}

            def filled(tile: Tile) -> Outcome[Tile]:
                rest = tuple((original if original is not None and item == COLOR_PASS else item, plane) for item, plane in tile.planes)
                if COLOR_PASS.name not in names:
                    return Ok(msgspec.structs.replace(tile, planes=rest))
                if (picture := planes.get(tile.view)) is None:
                    return Error(Fault.of(Reason.ABSENT, tile.view, member=COLOR_PASS.name))
                height, width = rest[0][1].shape[:2]
                bottom = len(picture) - tile.y
                color = picture[bottom - height : bottom, tile.x : tile.x + width]
                return Ok(msgspec.structs.replace(tile, planes=((COLOR_PASS, color), *rest)))

            return (tile.bind(filled) for tile in self.tiles(wanted))

        return LayerPasses(passes=(COLOR_PASS, *((original,) if original is not None else ()), *kept), metadata=self.metadata, tiles=decoded)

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
            return self.file.planes(item.layer.picked(item.channels) for item in held).map(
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


_OWN: Final = ContextVar[Mapping[int, Mapping[str, Value]]](f"{__name__}_own", default=MappingProxyType({}))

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


# --- [SETTINGS]


def own_settings(scene: bpy.types.Scene, /) -> Mapping[str, Value]:
    """Returns the settings by data path that a render has a scene hold otherwise for its own work, with the values someone gave them."""
    return _OWN.get().get(scene.session_uid, {})


def hold_settings(scope: ExitStack, scene: bpy.types.Scene, values: Mapping[str, Value], /) -> Outcome[None]:
    """Has a scene hold settings a render works with until the scope unwinds, while `own_settings` answers for those before."""

    def kept(prior: Mapping[str, Value | BpyStruct]) -> None:
        before = {path: value for path, value in prior.items() if not isinstance(value, bpy.types.bpy_struct)}
        token = _OWN.set({**_OWN.get(), scene.session_uid: {**before, **own_settings(scene)}})
        scope.callback(_OWN.reset, token)

    return write(scene, values, scope=scope).map(kept)


# --- [ENGINE]


@contextmanager
def replaying(namespace: str, scenes: tuple[bpy.types.Scene, ...], passes: Callable[[bpy.types.Scene, str], Outcome[LayerPasses | None]], /) -> Generator[Outcome[None]]:
    """Has scenes render finished passes for the scope, `None` for a view layer that has none, and gives each its own engine back."""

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
    with registered(kind) as entered, ExitStack() as scope:
        yield entered.bind(lambda _: accumulated(hold_settings(scope, scene, {"render.engine": identifier}) for scene in scenes)).map(lambda _: None)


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

__all__ = ["COLOR_PASS", "EnginePass", "LayerPasses", "PassSource", "ScenePasses", "StoredTile", "Tile", "own_settings", "replaying", "stored_layers"]
