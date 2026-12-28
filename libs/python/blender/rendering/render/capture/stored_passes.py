"""Passes of a scene kept on disk, whole frames or tiles, which a render reads back in place of rendering them again."""

from collections.abc import Callable, Collection, Iterable
from contextlib import ExitStack
from functools import partial
from itertools import chain
import os
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Final

import bpy
from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import struct_at
from rasm.datablocks.rna.writes import write
from rasm.rasters.color.processors import color_space
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.multilayer import Multilayer, Pass, PassRole
from rasm.rasters.frames import Rectangle
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.files import make_folder, remove_file
from rasm.records.hashes import content_hash, file_hash
from rasm.render.cameras.views import render_views
from rasm.render.capture.slots import private_slot
from rasm.render.execution.render import framed_region, render, RenderCall, rendered_as, rendered_scenes
from rasm.render.execution.replay import COLOR_PASS, EnginePass, LayerPasses, MOTION_PASS, ScenePasses, stored_layers, StoredTile, Tile
from rasm.render.formats import OutputFormat
from rasm.render.resolution.regions import Framing
from rasm.render.view_layers.passes import enable_passes, PassRequest
from rasm.render.view_layers.selection import layer_of, rendered_layers
from rasm.render_jobs.queues.inventory import tile_regions

# --- [VALUES] ---------------------------------------------------------------------------

DENOISER_REACH: Final = 202
GUIDES: Final = ("Denoising Normal", "Denoising Albedo")
NOISY_PASS: Final = EnginePass(name="Noisy Image", chanid="RGBA")

# --- [TYPES] ----------------------------------------------------------------------------


class _Region(msgspec.Struct, frozen=True, kw_only=True):
    """Pixels of a tile, and those rendered for it, both from the bottom left of the frame, `area` the corner the render starts at."""

    area: tuple[int, int]
    tile: tuple[int, int, int, int]
    rendered: tuple[int, int, int, int]

    def stored(self, file: Multilayer, /) -> StoredTile:
        """Places a file of the rendered pixels where its tile goes."""
        (x, y, width, height), (left, bottom, _, tall) = self.tile, self.rendered
        window = OpenImageIO.ROI(x - left, x - left + width, tall - (y - bottom) - height, tall - (y - bottom))
        return StoredTile(file=file, x=x - self.area[0], y=y - self.area[1], window=None if self.tile == self.rendered else window)


class StoredPasses(msgspec.Struct, frozen=True, kw_only=True):
    """Passes of a scene kept in a folder, where `read` renders just the tiles that are missing or damaged.

    Tiles of one frame may come from different machines that share the folder. Cycles denoises a frame once all its tiles are there, so they leave no edges.

    Attributes:
        folder: Folder of one state of a scene and those its compositor reads. A changed scene needs another one.
        tile: Side of the square tiles in pixels, `None` for whole frames.
        overlap: Pixels rendered past each edge of a tile and dropped again, for what looks across it, such as EEVEE's screen-space effects.
        vectors: Names of the scenes whose motion vectors are kept.
    """

    folder: Path
    tile: int | None = None
    overlap: int = 0
    vectors: tuple[str, ...] = ()

    def read(self, scene: bpy.types.Scene, frame: int, /) -> Outcome[ScenePasses]:
        """Returns the passes of a frame as a `RenderCall` takes them, at the size the scene is set to."""
        regions = self._regions(scene)
        return accumulated(self._stored(scene, frame, index, region) for index, region in enumerate(regions)).bind(
            lambda tiles: _denoised(scene, frame, tiles) if self.tile is not None else Ok(stored_layers(_layer_names(scene), tiles))
        )

    def store(self, scene: bpy.types.Scene, frame: int, tile: int, /) -> Outcome[None]:
        """Renders one tile of a frame where it is missing, of the scene and every scene its compositor reads."""

        def kept(source: bpy.types.Scene) -> Outcome[StoredTile]:
            with ExitStack() as scope:
                sized = rendered_as(scope, source, scene)
                regions = self._regions(source)
                return sized.bind(
                    lambda _: self._stored(source, frame, tile, regions[tile]) if tile < len(regions) else Error(Fault.of(Reason.OUTSIDE, source, tile, member=f"a tile below {len(regions)}"))
                )

        return accumulated(map(kept, rendered_scenes(scene))).map(lambda _: None)

    def remove(self, frame: int, /) -> Outcome[None]:
        """Removes what is stored of a frame of every scene, tiles of another size included, once nothing reads it any more."""
        return accumulated(remove_file(path) for path in self.folder.glob(f"*/{frame}_*.exr")).map(lambda _: None)

    # --- [TILES]

    def _regions(self, scene: bpy.types.Scene, /) -> tuple[_Region, ...]:
        framing = Framing.of(scene.render)
        (_, tall), window = framing.bounds
        left, bottom, width, height = window.xbegin, tall - window.yend, window.width, window.height
        reach = max(self.overlap, DENOISER_REACH if any(_denoises(scene, layer) and _cycles(layer, "use_pass_shadow_catcher") for layer in rendered_layers(scene)) else 0)

        def grown(x: int, y: int, across: int, up: int) -> tuple[int, int, int, int]:
            west, south = max(x - reach, 0), max(y - reach, 0)
            return left + west, bottom + south, min(x + across + reach, width) - west, min(y + up + reach, height) - south

        tiles = ((0, 0, width, height),) if self.tile is None else tile_regions((width, height), self.tile)
        return tuple(_Region(area=(left, bottom), tile=(left + x, bottom + y, across, up), rendered=grown(x, y, across, up)) for x, y, across, up in tiles)

    def _stored(self, scene: bpy.types.Scene, frame: int, index: int, region: _Region, /) -> Outcome[StoredTile]:
        sample = SceneFrame(frame, scene.frame_subframe if frame == scene.frame_current else 0.0)
        folder, stem = self.folder / content_hash(str, scene.name).hex(), f"{frame + sample.subframe if sample.subframe else frame}_{self.tile or 0}_{index}"
        names, (width, height) = _layer_names(scene), region.rendered[2:]

        def whole(path: Path) -> Outcome[Multilayer]:
            def held(file: Multilayer) -> bool:
                header = file.parts[0]
                return (
                    (header.get_string_attribute("Scene"), header.width, header.height) == (scene.name, width, height)
                    and catch(int, exception=ValueError)(header.get_string_attribute("Frame")) == Ok(frame)
                    and stored_layers(names, (StoredTile(file=file),)).keys() == set(names)
                )

            return Multilayer.read(path).filter_with(held, lambda _: Fault.of(Reason.INVALID, path, member="scene, frame, size and layers of the tile"))

        def intact(path: Path) -> bool:
            return file_hash(path).map(lambda found: found.hex() == path.stem.rpartition("-")[2]).default_value(value=False)

        def rendered() -> Outcome[Multilayer]:
            def made_in(directory: Path) -> Outcome[Multilayer]:
                with ExitStack() as scope:
                    noisy = _keep_noisy(scope, scene) if self.tile is not None else Ok(None)
                    bounds = None if self.tile is None and not scene.render.use_border else _border(region.rendered, Framing.of(scene.render).size)
                    captured = partial(
                        capture_passes,
                        scene,
                        sample,
                        directory / "tile.exr",
                        PyOpenColorIO.GetCurrentConfig(),
                        passes=frozenset({"use_pass_vector"}) if scene.name in self.vectors else frozenset(),
                        region=bounds,
                    )
                    return (
                        noisy
                        .bind(lambda _: captured())
                        .bind(lambda made: whole(made).bind(lambda _: file_hash(made)).bind(lambda digest: _replaced(made, folder / f"{stem}-{digest.hex()}.exr")))
                        .bind(Multilayer.read)
                    )

            return _staged(folder, made_in)

        found = next((answer.ok for path in sorted(folder.glob(f"{stem}-*.exr")) if intact(path) and isinstance(answer := whole(path), Ok)), None)
        return (rendered() if found is None else Ok(found)).map(region.stored)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _layer_names(scene: bpy.types.Scene, /) -> tuple[str, ...]:
    return tuple(layer.name for layer in rendered_layers(scene))


def _border(pixels: tuple[int, int, int, int], size: tuple[int, int], /) -> Rectangle:
    """Returns the render border of a pixel rectangle. Blender multiplies it by the size in single precision and drops the fraction, so each edge lies in the middle of its pixel."""
    (x, y, width, height), (across, up) = pixels, size
    return Rectangle(left=(x + 0.5) / across, bottom=(y + 0.5) / up, right=min((x + width + 0.5) / across, 1.0), top=min((y + height + 0.5) / up, 1.0))


def _area(tiles: tuple[StoredTile, ...], /) -> tuple[int, int]:
    shapes = tuple((tile, tile.window or tile.file.parts[0].roi) for tile in tiles)
    return max(tile.x + shape.width for tile, shape in shapes), max(tile.y + shape.height for tile, shape in shapes)


def _cycles(owner: bpy.types.Scene | bpy.types.ViewLayer, name: str, /) -> bool:
    return struct_at(owner, "cycles").map(lambda settings: getattr(settings, name, False) is True).default_value(value=False)


def _denoises(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, /) -> bool:
    return scene.render.engine == "CYCLES" and _cycles(scene, "use_denoising") and _cycles(layer, "use_denoising")


def _joins(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, /) -> bool:
    return _denoises(scene, layer) and not _cycles(layer, "use_pass_shadow_catcher")


def _keep_noisy(scope: ExitStack, scene: bpy.types.Scene, /) -> Outcome[None]:
    noisy = {"cycles.use_denoising": False, "cycles.denoising_store_passes": True}
    return accumulated(write(layer, noisy, scope=scope) for layer in rendered_layers(scene) if _joins(scene, layer)).map(lambda _: None)


def _denoised(scene: bpy.types.Scene, frame: int, tiles: tuple[StoredTile, ...], /) -> Outcome[ScenePasses]:
    """Joins the tiles of each layer that Cycles would denoise and denoises them as one picture, which stays in the folder until a tile changes."""
    layers, key = stored_layers(_layer_names(scene), tiles), content_hash(StoredPasses, *(tile.file.path.name for tile in tiles)).hex()
    size, folder, views = _area(tiles), tiles[0].file.path.parent, tuple(view.name for view in render_views(scene.render)) or ("",)

    def finished(layer: bpy.types.ViewLayer) -> Outcome[tuple[str, LayerPasses]]:
        held = layers[layer.name]
        if not _joins(scene, layer):
            return Ok((layer.name, held))

        def cleaned(view: str) -> Outcome[StoredTile]:
            target = folder / f"{frame}_denoised_{content_hash(str, layer.name, view).hex()}-{key}.exr"
            joined = Ok(target) if target.is_file() else _staged(folder, lambda directory: _denoise(scene, layer, held, view, size, directory).bind(lambda path: _replaced(path, target)))
            return joined.bind(Multilayer.read).map(lambda file: StoredTile(file=file, view=view))

        def replaced(files: tuple[StoredTile, ...]) -> tuple[str, LayerPasses]:
            stores = _cycles(layer, "denoising_store_passes")
            kept = tuple(item for item in held.passes if item != COLOR_PASS and (stores or not item.name.startswith("Denoising ")))
            pictures = tuple(stored_layers((layer.name,), (file,))[layer.name] for file in files)

            def decoded(names: Collection[str]) -> Iterable[Outcome[Tile]]:
                noisy = (tile.map(_as_noisy) for tile in (held.tiles({COLOR_PASS.name}) if NOISY_PASS.name in names else ()))
                return chain(chain.from_iterable(picture.tiles({COLOR_PASS.name} & set(names)) for picture in pictures), noisy, held.tiles(set(names) - {COLOR_PASS.name}))

            return layer.name, LayerPasses(passes=(COLOR_PASS, *((NOISY_PASS,) if stores else ()), *kept), metadata=held.metadata, tiles=decoded)

        return accumulated(map(cleaned, views)).map(replaced)

    return accumulated(map(finished, rendered_layers(scene))).map(dict[str, LayerPasses])


def _as_noisy(tile: Tile, /) -> Tile:
    return msgspec.structs.replace(tile, planes=tuple((NOISY_PASS, plane) for _, plane in tile.planes))


def _staged[T](folder: Path, made: Callable[[Path], Outcome[T]], /) -> Outcome[T]:
    try:
        with TemporaryDirectory(dir=make_folder(folder).default_value(folder), prefix=".") as directory:
            return made(Path(directory))
    except OSError as error:
        return Error(Fault.of(Reason.UNWRITABLE, folder, error))


def _replaced(path: Path, target: Path, /) -> Outcome[Path]:
    stem = target.stem.rpartition("-")[0]

    def moved() -> Path:
        path.replace(target)
        for old in target.parent.glob(f"{stem}-*.exr") if stem else ():
            if old != target:
                old.unlink(missing_ok=True)
        return target

    return catch(moved, exception=OSError)().map_error(partial(Fault.of, Reason.UNWRITABLE, target))


def _denoise(scene: bpy.types.Scene, layer: bpy.types.ViewLayer, held: LayerPasses, view: str, size: tuple[int, int], folder: Path, /) -> Outcome[Path]:
    """Writes one layer's noisy picture with its guides whole and has Cycles denoise the file."""
    channels = {COLOR_PASS.name: COLOR_PASS.chanid, GUIDES[0]: "XYZ", GUIDES[1]: "RGB", MOTION_PASS.name: MOTION_PASS.chanid}
    noisy, done = folder / "noisy.exr", folder / "denoised.exr"

    def plane(item: Pass) -> Outcome[NDArray[numpy.float32]]:
        name = item.layer.removeprefix(f"{layer.name}.")
        return Ok(numpy.zeros((*size[::-1], len(item.channels)), numpy.float32)) if name == MOTION_PASS.name else held.whole({name}, size).map(lambda views: views[view].planes[0][1])

    passes = tuple(Pass(layer=f"{layer.name}.{name}", channels=tuple(chanid), role=PassRole.DATA) for name, chanid in channels.items())
    written = Multilayer.written(noisy, (passes,), Storage(depth=Depth.FLOAT), size, {name: value for name, value in held.metadata if name.startswith("cycles.")}, plane)

    def cleaned(path: Path) -> Outcome[Path]:
        override = bpy.context.temp_override(scene=scene, view_layer=layer)
        return call_operator(bpy.ops.cycles.denoise_animation, {"input_filepath": str(path), "output_filepath": str(done)}, override=override).map(lambda _: done)

    return written.bind(cleaned)


def capture_passes(
    scene: bpy.types.Scene,
    sample: SceneFrame,
    path: Path,
    config: PyOpenColorIO.Config,
    /,
    *,
    layers: tuple[str, ...] | None = None,
    passes: frozenset[str] = frozenset(),
    region: Rectangle | None = None,
) -> Outcome[Path]:
    """Renders a frame of a scene alone, without its effects, sequencer or own output, into a 32-bit multilayer EXR.

    Args:
        scene: Scene to render, back at its own frame afterwards.
        sample: Frame and share of the way to the next.
        path: File to write.
        config: Color definitions, whose scene-linear space the file is in.
        layers: View layers to render, `None` for those in use.
        passes: Data paths of the passes to turn on for each layer beside those already on, such as `use_pass_z`.
        region: Part of the frame the file holds alone, `None` for what the scene renders.

    Returns:
        The path, or the faults of a layer, a setting or the render.
    """
    settings = scene.render

    def captured(chosen: tuple[bpy.types.ViewLayer, ...], space: PyOpenColorIO.ColorSpace) -> Outcome[Path]:
        with ExitStack() as scope:
            SceneFrame.preserve(scope, scene)
            alone = write(
                settings,
                {
                    "use_compositing": False,
                    "use_sequencer": False,
                    "use_render_cache": False,
                    "use_file_extension": False,
                    "use_stamp": False,
                    "use_stamp_frame": True,
                    "use_stamp_scene": True,
                    "filepath": os.fsdecode(bpy.path.template_escape(os.fspath(path))),
                },
                scope=scope,
            )
            sample.apply(scene)
            requests = tuple(PassRequest(layer=held.name, passes=passes | {"use_pass_combined"}) for held in chosen)
            call = RenderCall(write=True, layers=tuple(held.name for held in chosen))
            return (
                alone
                .bind(lambda _: private_slot(scope, scene))
                .bind(lambda _: enable_passes(scene, requests, scope=scope))
                .bind(lambda _: Ok(None) if region is None else framed_region(scope, settings, region, crop=True))
                .bind(lambda _: write(settings.image_settings, OutputFormat.lossless(space.getName(), layered=True).values, scope=scope))
                .bind(lambda _: render(scene, call, namespace=__name__))
                .bind(lambda files: Ok(path) if files else Error(Fault.of(Reason.FAILED, scene, path, member="a file of the render")))
            )

    chosen = Ok(rendered_layers(scene)) if layers is None else accumulated(layer_of(scene, name) for name in layers)
    return chosen.bind(lambda held: color_space(config, PyOpenColorIO.ROLE_SCENE_LINEAR).bind(lambda space: captured(held, space)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["StoredPasses"]
