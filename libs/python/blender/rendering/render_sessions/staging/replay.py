"""Layer-specific render pass replay from memory or private files."""

from collections.abc import Callable, Mapping
from functools import partial
from itertools import accumulate
from pathlib import Path

import bpy
from expression import Ok
from expression.extra.result import catch
import numpy

from rasm.datablocks.evaluation.depsgraph import SceneSample
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import Fault, Outcome, Reason
from rasm.render_outputs.framing.regions import Framing
from rasm.render_sessions.execution.engine import Tile

# --- [TYPES] ----------------------------------------------------------------------------


class Replay:
    """Retains one frame's tiles in memory or reopens layers from captured files."""

    __slots__ = ("readers",)

    def __init__(self) -> None:
        """Start with no layers retained for replay."""
        self.readers: dict[tuple[SceneSample, int], Callable[[str], Outcome[tuple[Tile, ...]]]] = {}

    def reader(self, sample: SceneSample, scene: bpy.types.Scene, /) -> Callable[[str], Outcome[tuple[Tile, ...]]] | None:
        """Returns the captured layer reader for this source and sample, if present."""
        return self.readers.get((sample, scene.session_uid))

    def captured(self, path: Path, source: bpy.types.Scene, sample: SceneSample) -> Outcome[None]:
        """Holds the capture's pass inventory and reads only the layer the engine requests."""
        framing = Framing.of(source.render)
        return Multilayer.read(path).map(
            lambda file: self.readers.update({(sample, source.session_uid): lambda layer: Tile.replayed(file, source, layer_name=layer, framing=framing).map(lambda found: found.get(layer, ()))})
        )

    def remember(self, path: Path, source: bpy.types.Scene, sample: SceneSample, tiles: Mapping[str, tuple[Tile, ...]], *, spill: bool) -> Outcome[None]:
        """Retains supplied tiles in memory for one sample or on disk for a render range."""
        key = sample, source.session_uid
        match spill:
            case False:
                self.readers[key] = lambda layer: Ok(tiles.get(layer, ()))
                return Ok(None)
            case True:
                pass

        rows = tuple(tile for found in tiles.values() for tile in found)
        offsets = accumulate((len(tile.planes) for tile in rows), initial=0)
        names = {layer: tuple((next(offsets), tile.x, tile.y, tile.view, tile.stamps, tuple(pass_ for pass_, _ in tile.planes)) for tile in found) for layer, found in tiles.items()}

        def loaded(layer: str) -> tuple[Tile, ...]:
            with numpy.load(path, allow_pickle=False) as saved:
                return tuple(
                    Tile(x=x, y=y, view=view, stamps=stamps, planes=((first, saved[f"arr_{offset}"]), *((pass_, saved[f"arr_{column}"]) for column, pass_ in enumerate(rest, offset + 1))))
                    for offset, x, y, view, stamps, passes in names.get(layer, ())
                    for first, *rest in (passes,)
                )

        planes = tuple(plane for tile in rows for _, plane in tile.planes)
        return (
            catch(numpy.savez, exception=OSError)(path, *planes, allow_pickle=False)
            .map_error(partial(Fault.of, Reason.UNWRITABLE, path))
            .map(lambda _: self.readers.update({key: lambda layer: catch(loaded, exception=OSError)(layer).map_error(partial(Fault.of, Reason.UNREADABLE, path))}))
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
