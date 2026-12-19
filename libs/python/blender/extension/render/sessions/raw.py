"""Private multi-part 32-bit float EXR receipts from one queue producer, shared across delivery processes."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack
from functools import partial
from hashlib import file_digest
from itertools import product
from pathlib import Path
from tempfile import TemporaryDirectory
from time import perf_counter

import bpy
from expression import Error, NOTHING, Ok, Option
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import OpenImageIO
import PyOpenColorIO

from rasm.imaging.files.multilayer import Multilayer
from rasm.records import accumulated, content_hash, Fault, Outcome, Reason
from rasm.rendering.batch.queue import Job

from ...data.lifecycle.identity import Identity
from ...scene.cameras import render_views
from ..layers.passes import used
from ..outputs.framing import Framing
from .execution import Engine, Tile
from .planning import neighbors, Temporal, TemporalPlane
from .staging import capture_passes

# --- [MODELS] ---------------------------------------------------------------------------


class RawStore(msgspec.Struct, frozen=True, kw_only=True):
    """Location, scope, and validation of a producer's private lossless 32-bit multi-part EXR receipts."""

    job: Job
    identity: Identity

    def folder(self, scene: bpy.types.Scene) -> Path:
        """A scene's frame receipts inside the producer snapshot's own raw directory."""
        return self.job.raw_path / content_hash(str, scene.name).hex()

    def decoded_tiles(self, file: Multilayer, scene: bpy.types.Scene, frame: int) -> Outcome[Mapping[str, tuple[Tile, ...]]]:
        """Decodes 32-bit float lossless multi-part EXR parts and verifies view, layer, and vector/depth coverage."""
        _, window = Framing.of(scene.render).bounds
        views = {view.name for view in render_views(scene.render)} or {""}
        passes = {Engine.combined.name, *((Engine.vector.name,) if scene.name == self.job.scene else ())}
        header = file.parts.get(0)

        def validated(tiles: Mapping[str, tuple[Tile, ...]]) -> Outcome[Mapping[str, tuple[Tile, ...]]]:
            valid = tiles.keys() == {layer.name for layer in used(scene)} and all(
                {tile.view for tile in layer} == views
                and all(passes <= {held.name for held, _ in tile.planes} and all(plane.shape[:2] == (window.height, window.width) for _, plane in tile.planes) for tile in layer)
                for layer in tiles.values()
            )
            return Ok(tiles) if valid else Error(Fault.of(Reason.INVALID, file.path, member="raw frame extent, layers, views and native passes"))

        match header:
            case header if header is not None and header.get_string_attribute("Scene") == scene.name and catch(int, exception=ValueError)(header.get_string_attribute("Frame")) == Ok(frame):
                return (
                    Tile.replayed(file, scene).bind(validated)
                    if all(spec.get_string_attribute("compression") in {"zip", "zips"} and all(kind == OpenImageIO.TypeFloat for kind in spec.get_channelformats()) for spec in file.parts.values())
                    else Error(Fault.of(Reason.INVALID, file.path, member="lossless 32-bit full-float multi-part EXR"))
                )
            case _:
                return Error(Fault.of(Reason.INVALID, file.path, member="native scene and frame metadata"))

    def read(self, scene: bpy.types.Scene, frame: int) -> Option[Mapping[str, tuple[Tile, ...]]]:
        """Looks up valid tiles; absent, incomplete or damaged receipts require a render."""
        digested = catch(file_sha256, exception=OSError)
        return next(
            (
                tiles
                for path in sorted(self.folder(scene).glob(f"{frame}-*.exr"))
                if digested(path) == Ok(path.stem.rpartition("-")[2])
                if (tiles := Multilayer.read(path).bind(lambda file: self.decoded_tiles(file, scene, frame)).to_option()).is_some()
            ),
            NOTHING,
        )

    def retain(self, scene: bpy.types.Scene, frame: int, path: Path) -> Outcome[Mapping[str, tuple[Tile, ...]]]:
        """Publishes a decoded complete private multi-part EXR atomically beside the source job."""
        folder = self.folder(scene)

        def published() -> None:
            target = folder / f"{frame}-{file_sha256(path)}.exr"
            path.replace(target)
            seq.iter(lambda stale: stale.unlink(missing_ok=True))(stale for stale in folder.glob(f"{frame}-*.exr") if stale != target)

        return (
            Multilayer
            .read(path)
            .bind(lambda file: self.decoded_tiles(file, scene, frame))
            .bind(lambda tiles: catch(published, exception=OSError)().map_error(partial(Fault.of, Reason.UNWRITABLE, folder)).map(lambda _: tiles))
        )

    def available(self, scene: bpy.types.Scene, frame: int) -> Outcome[Mapping[str, tuple[Tile, ...]]]:
        """Returns a valid receipt, rendering the identical source scope at 32-bit multi-part EXR if it needs repair."""

        def captured() -> Outcome[Mapping[str, tuple[Tile, ...]]]:
            started = perf_counter()
            folder = self.folder(scene)

            def reported(tiles: Mapping[str, tuple[Tile, ...]]) -> Mapping[str, tuple[Tile, ...]]:
                self.identity.telemetry.logger.info("Temporal source captured", scene=scene.name, frame=frame, engine=scene.render.engine, seconds=perf_counter() - started)
                return tiles

            def rendered(_: None) -> Outcome[Mapping[str, tuple[Tile, ...]]]:
                with TemporaryDirectory(dir=folder) as directory, raw_flags(scene, vectors=scene.name == self.job.scene):
                    path = Path(directory) / f"capture-frame-{frame}.exr"
                    return capture_passes(self.identity, scene, frame, path, PyOpenColorIO.GetCurrentConfig()).bind(lambda _: self.retain(scene, frame, path)).map(reported)

            return catch(folder.mkdir, exception=OSError)(parents=True, exist_ok=True).map_error(partial(Fault.of, Reason.UNWRITABLE, folder)).bind(rendered)

        return self.read(scene, frame).map(Ok).default_with(captured)

    def following(self, blend: Temporal) -> Callable[[bpy.types.Scene, int], Outcome[Mapping[str, tuple[Tile, ...]]]]:
        """Replays reconstructed Combined alongside the center frame's remaining passes."""

        def reconstructed(
            scene: bpy.types.Scene, current: Mapping[str, tuple[Tile, ...]], previous: Mapping[str, tuple[Tile, ...]] | None, following: Mapping[str, tuple[Tile, ...]] | None
        ) -> Outcome[Mapping[str, tuple[Tile, ...]]]:
            def updated(layer: str, tile: Tile) -> Outcome[Tile]:
                def source(tiles: Mapping[str, tuple[Tile, ...]] | None) -> TemporalPlane | None:
                    return temporal_plane(next(found for found in tiles[layer] if found.view == tile.view)) if tiles is not None else None

                return blend(self.identity, scene, temporal_plane(tile), source(previous), source(following)).map(
                    lambda beauty: msgspec.structs.replace(tile, planes=tuple((held, beauty if held == Engine.combined else plane) for held, plane in tile.planes))
                )

            return accumulated(accumulated(updated(layer, tile) for tile in tiles).map(lambda found: (layer, found)) for layer, tiles in current.items()).map(dict[str, tuple[Tile, ...]])

        def read(scene: bpy.types.Scene, frame: int) -> Outcome[Mapping[str, tuple[Tile, ...]]]:
            def ensured(number: int | None) -> Outcome[Mapping[str, tuple[Tile, ...]] | None]:
                return self.available(scene, number).map(lambda tiles: tiles) if number is not None else Ok(None)

            match scene.name:
                case name if name == self.job.scene:
                    previous, following = neighbors(self.job.frames, self.job.camera, frame)
                    return accumulated((self.available(scene, frame), ensured(previous), ensured(following))).bind(lambda tiles: reconstructed(scene, tiles[0], tiles[1], tiles[2]))
                case _:
                    return self.available(scene, frame)

        return read


# --- [OPERATIONS] -----------------------------------------------------------------------


def file_sha256(path: Path) -> str:
    """Reads the exact encoded receipt bytes, including its complete pass inventory."""
    with path.open("rb") as source:
        return file_digest(source, "sha256").hexdigest()


@contextmanager
def raw_flags(scene: bpy.types.Scene, *, vectors: bool, depth: bool = False) -> Generator[None]:
    """Enables 32-bit raw passes (combined, vector, optional depth) and non-interleaved multi-part EXR while preserving delivery settings."""
    with ExitStack() as scope:
        flags = ("use_pass_combined", *(("use_pass_vector",) if vectors else ()), *(("use_pass_z",) if depth else ()))
        settings = scene.render.image_settings
        scope.callback(setattr, settings, "use_exr_interleave", settings.use_exr_interleave)
        scope.callback(setattr, settings, "color_depth", settings.color_depth)
        settings.use_exr_interleave = False
        if vectors or depth:
            settings.color_depth = "32"

        def enabled(pair: tuple[bpy.types.ViewLayer, str], /) -> None:
            layer, flag = pair
            scope.callback(setattr, layer, flag, getattr(layer, flag))
            setattr(layer, flag, True)

        seq.iter(enabled)(product(used(scene), flags))
        yield


def temporal_plane(tile: Tile) -> TemporalPlane:
    """Selects the canonical native color and motion planes already validated on read."""
    declared = dict(tile.planes)
    return declared[Engine.combined], declared[Engine.vector]


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RawStore", "raw_flags"]
