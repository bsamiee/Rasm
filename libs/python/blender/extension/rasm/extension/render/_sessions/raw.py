"""Private EXR receipts from one queue producer, shared across delivery processes."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack
from functools import partial
from hashlib import file_digest
from pathlib import Path
from tempfile import TemporaryDirectory
from time import perf_counter

import bpy
from expression import Error, NOTHING, Ok, Option
from expression.extra.result import catch
import msgspec
import OpenImageIO
import PyOpenColorIO

from rasm.extension.data._lifecycle.identity import Identity
from rasm.extension.render._outputs.framing import Framing
from rasm.extension.render._sessions.engines import Engine, Tile
from rasm.extension.render._sessions.followups import neighbors, Temporal, TemporalPlane
from rasm.extension.render._sessions.staging import capture_passes
from rasm.extension.render._view_layers.passes import used
from rasm.extension.scene.cameras import render_views
from rasm.imaging import Multilayer
from rasm.records import accumulated, content_hash, Fault, Outcome, Reason
from rasm.rendering import Job

# --- [MODELS] ---------------------------------------------------------------------------


class RawStore(msgspec.Struct, frozen=True, kw_only=True):
    """Location, scope, and validation of a producer's private lossless receipts."""

    job: Job
    identity: Identity

    def folder(self, scene: bpy.types.Scene) -> Path:
        """A scene's frame receipts inside the producer snapshot's own raw directory."""
        return self.job.raw_path / content_hash(str, scene.name).hex()

    def _tiles(self, file: Multilayer, scene: bpy.types.Scene, frame: int) -> Outcome[Mapping[str, tuple[Tile, ...]]]:
        """Decode full-float lossless parts and verify the current view and layer coverage."""
        _, window = Framing.of(scene.render).bounds
        views = {view.name for view in render_views(scene.render)} or {""}
        passes = {Engine.combined.name, *((Engine.vector.name,) if scene.name == self.job.scene else ())}
        header = file.parts.get(0)
        if header is None or header.get_string_attribute("Scene") != scene.name or catch(int, exception=ValueError)(header.get_string_attribute("Frame")) != Ok(frame):
            return Error(Fault.of(Reason.INVALID, file.path, member="native scene and frame metadata"))

        def validated(tiles: Mapping[str, tuple[Tile, ...]]) -> Outcome[Mapping[str, tuple[Tile, ...]]]:
            valid = tiles.keys() == {layer.name for layer in used(scene)} and all(
                {tile.view for tile in layer} == views
                and all(passes <= {held.name for held, _ in tile.planes} and all(plane.shape[:2] == (window.height, window.width) for _, plane in tile.planes) for tile in layer)
                for layer in tiles.values()
            )
            return Ok(tiles) if valid else Error(Fault.of(Reason.INVALID, file.path, member="raw frame extent, layers, views and native passes"))

        if not all(spec.get_string_attribute("compression") in {"zip", "zips"} and all(kind == OpenImageIO.TypeFloat for kind in spec.get_channelformats()) for spec in file.parts.values()):
            return Error(Fault.of(Reason.INVALID, file.path, member="lossless full-float EXR"))
        return Tile.replayed(file, scene).bind(validated)

    def read(self, scene: bpy.types.Scene, frame: int) -> Option[Mapping[str, tuple[Tile, ...]]]:
        """Looks up valid tiles; absent, incomplete or damaged receipts require a render."""
        for path in self.folder(scene).glob(f"{frame}-*.exr"):
            if catch(_digest, exception=OSError)(path) != Ok(path.stem.rpartition("-")[2]):
                continue
            if (tiles := Multilayer.read(path).bind(lambda file: self._tiles(file, scene, frame)).to_option()).is_some():
                return tiles
        return NOTHING

    def retain(self, scene: bpy.types.Scene, frame: int, path: Path) -> Outcome[Mapping[str, tuple[Tile, ...]]]:
        """Publishes a decoded complete private file atomically beside the source job."""
        folder = self.folder(scene)

        def published() -> None:
            target = folder / f"{frame}-{_digest(path)}.exr"
            path.replace(target)
            for stale in folder.glob(f"{frame}-*.exr"):
                if stale != target:
                    stale.unlink(missing_ok=True)

        return (
            Multilayer
            .read(path)
            .bind(lambda file: self._tiles(file, scene, frame))
            .bind(lambda tiles: catch(published, exception=OSError)().map_error(partial(Fault.of, Reason.UNWRITABLE, folder)).map(lambda _: tiles))
        )

    def available(self, scene: bpy.types.Scene, frame: int) -> Outcome[Mapping[str, tuple[Tile, ...]]]:
        """Returns a valid receipt, rendering the identical source scope if it needs repair."""

        def captured() -> Outcome[Mapping[str, tuple[Tile, ...]]]:
            started = perf_counter()
            folder = self.folder(scene)

            def reported(tiles: Mapping[str, tuple[Tile, ...]]) -> Mapping[str, tuple[Tile, ...]]:
                self.identity.reports.logger.info("Temporal source captured", scene=scene.name, frame=frame, engine=scene.render.engine, seconds=perf_counter() - started)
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
                    return _plane(next(found for found in tiles[layer] if found.view == tile.view)) if tiles is not None else None

                return blend(self.identity, scene, _plane(tile), source(previous), source(following)).map(
                    lambda beauty: msgspec.structs.replace(tile, planes=tuple((held, beauty if held == Engine.combined else plane) for held, plane in tile.planes))
                )

            return accumulated(accumulated(updated(layer, tile) for tile in tiles).map(lambda found: (layer, found)) for layer, tiles in current.items()).map(dict[str, tuple[Tile, ...]])

        def read(scene: bpy.types.Scene, frame: int) -> Outcome[Mapping[str, tuple[Tile, ...]]]:
            if scene.name != self.job.scene:
                return self.available(scene, frame)
            previous, following = neighbors(self.job.frames, self.job.camera, frame)

            def ensured(number: int | None) -> Outcome[Mapping[str, tuple[Tile, ...]] | None]:
                return self.available(scene, number).map(lambda tiles: tiles) if number is not None else Ok(None)

            return accumulated((self.available(scene, frame), ensured(previous), ensured(following))).bind(lambda tiles: reconstructed(scene, tiles[0], tiles[1], tiles[2]))

        return read


# --- [OPERATIONS] -----------------------------------------------------------------------


def _digest(path: Path) -> str:
    """Reads the exact encoded receipt bytes, including its complete pass inventory."""
    with path.open("rb") as source:
        return file_digest(source, "sha256").hexdigest()


@contextmanager
def raw_flags(scene: bpy.types.Scene, *, vectors: bool) -> Generator[None]:
    """Enables raw passes for the selected layers while preserving delivery routing settings."""
    with ExitStack() as scope:
        flags = ("use_pass_combined", "use_pass_vector") if vectors else ("use_pass_combined",)
        for layer in used(scene):
            for flag in flags:
                scope.callback(setattr, layer, flag, getattr(layer, flag))
                setattr(layer, flag, True)
        yield


def _plane(tile: Tile) -> TemporalPlane:
    """Selects the canonical native color and motion planes already validated on read."""
    declared = dict(tile.planes)
    return declared[Engine.combined], declared[Engine.vector]


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RawStore"]
