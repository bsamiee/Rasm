"""Private multi-part 32-bit float EXR receipts from one queue producer, shared across delivery processes."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import lru_cache, partial
from hashlib import file_digest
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

from rasm.imaging.analysis.temporal import TemporalFrame
from rasm.imaging.files.multilayer import Multilayer
from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason
from rasm.records.stores import content_hash
from rasm.rendering.batch.queue import Job

from ...data.lifecycle.identity import Identity
from ...scene.cameras import render_views
from ..layers.passes import used
from ..outputs.frames import SceneSample
from ..outputs.framing import Framing
from .capture import capture_passes
from .engine import Engine, Tile
from .planning import neighbors, Temporal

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
        passes = {Engine.combined, Engine.vector} if scene.name == self.job.scene else {Engine.combined}
        shape = window.height, window.width
        header = file.parts.get(0)

        def validated(tiles: Mapping[str, tuple[Tile, ...]]) -> Outcome[Mapping[str, tuple[Tile, ...]]]:
            valid = tiles.keys() == {layer.name for layer in used(scene)} and all(
                {tile.view for tile in layer} == views and all(passes <= {held for held, _ in tile.planes} and all(plane.shape[:2] == shape for _, plane in tile.planes) for tile in layer)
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
                with TemporaryDirectory(dir=folder) as directory:
                    path = Path(directory) / f"capture-frame-{frame}.exr"
                    return (
                        capture_passes(self.identity, scene, frame, path, PyOpenColorIO.GetCurrentConfig(), vectors=scene.name == self.job.scene)
                        .bind(lambda _: self.retain(scene, frame, path))
                        .map(reported)
                    )

            return catch(folder.mkdir, exception=OSError)(parents=True, exist_ok=True).map_error(partial(Fault.of, Reason.UNWRITABLE, folder)).bind(rendered)

        sample = SceneSample(frame)
        with ExitStack() as restored:
            match SceneSample.of(scene):
                case current if current != sample:
                    SceneSample.preserve(restored, scene)
                    sample.apply(scene)
            return self.read(scene, frame).map(Ok).default_with(captured)

    def following(self, blend: Temporal) -> Callable[[bpy.types.Scene, int], Outcome[Mapping[str, tuple[Tile, ...]]]]:
        """Replays reconstructed Combined, retaining the center and its immediate neighbors for consecutive deliveries."""
        receipts = lru_cache(maxsize=3)(self.available)

        def reconstructed(
            scene: bpy.types.Scene, current: Mapping[str, tuple[Tile, ...]], previous: Mapping[str, tuple[Tile, ...]] | None, following: Mapping[str, tuple[Tile, ...]] | None
        ) -> Outcome[Mapping[str, tuple[Tile, ...]]]:
            def exposure(tile: Tile) -> TemporalFrame:
                planes = dict(tile.planes)
                return TemporalFrame(color=planes[Engine.combined], motion=planes[Engine.vector])

            before, after = ({(layer, tile.view): exposure(tile) for layer, tiles in (held or {}).items() for tile in tiles} for held in (previous, following))

            def updated(layer: str, tile: Tile) -> Outcome[Tile]:
                view = layer, tile.view
                return blend(self.identity, scene, exposure(tile), before.get(view), after.get(view)).map(
                    lambda beauty: msgspec.structs.replace(tile, planes=tuple((held, beauty if held == Engine.combined else plane) for held, plane in tile.planes))
                )

            return accumulated(accumulated(updated(layer, tile) for tile in tiles).map(lambda found: (layer, found)) for layer, tiles in current.items()).map(dict[str, tuple[Tile, ...]])

        def read(scene: bpy.types.Scene, frame: int) -> Outcome[Mapping[str, tuple[Tile, ...]]]:
            def ensured(number: int | None) -> Outcome[Mapping[str, tuple[Tile, ...]] | None]:
                return receipts(scene, number).map(lambda tiles: tiles) if number is not None else Ok(None)

            match scene.name:
                case name if name == self.job.scene:
                    previous, following = neighbors(self.job.frames, self.job.camera, frame)
                    return joined(partial(reconstructed, scene), receipts(scene, frame), ensured(previous), ensured(following))
                case _:
                    return self.available(scene, frame)

        return read


# --- [OPERATIONS] -----------------------------------------------------------------------


def file_sha256(path: Path) -> str:
    """Reads the exact encoded receipt bytes, including its complete pass inventory."""
    with path.open("rb") as source:
        return file_digest(source, "sha256").hexdigest()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RawStore"]
