"""Darkroom effect tiles rendered at Blender's preview size over the preview surface, one effect per tile ranked across the optics, grade, formation, and finish phases."""

from collections.abc import Callable
from itertools import islice, zip_longest
from types import ModuleType

import bpy
from expression.collections import seq
import numpy
from numpy.typing import NDArray
import pytest

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.render.compositor.catalog import OfferedEffects
from rasm.blender.render.previews.tiles import EffectTiles
from rasm.blender_host.pixels import assert_non_black, assert_pixels_close
from rasm.blender_host.telemetry import no_datablock_leaks
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

TILES = (pytest.param(4, id="tiles=4"), pytest.param(16, id="tiles=16"))

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.usefixtures("sampler")
@pytest.mark.parametrize("count", TILES)
def test_preview_tiles(
    benchmark: BenchmarkFixture, installed: Callable[[str], ModuleType], identity: Identity, camera_scene: bpy.types.Scene, offered: OfferedEffects, tiles: EffectTiles, count: int
) -> None:
    """Measures one batch of single-effect tiles through the catalog's tile renderer, each tile matching its untimed first render."""
    effects = tuple(islice((rank[0] for row in zip_longest(*(phase.ranked for phase in offered.phases)) for rank in row if rank), count))
    assert len(effects) == count
    recipes = installed("rasm.blender.render.compositor.recipes")
    entry = installed("rasm.blender.render.compositor.effects").Entry
    records = tuple(recipes.Valued(entry(settled(effect.seeded(camera_scene)))) for effect in effects)
    side = bpy.app.render_preview_size

    def batch() -> tuple[NDArray[numpy.float32], ...]:
        return tuple(settled(tiles.rendered(identity, record, side, camera_scene)) for record in records)

    def verified(sample: tuple[str, NDArray[numpy.float32], NDArray[numpy.float32]]) -> None:
        name, tile, first = sample
        assert tile.shape == (side, side, 4)
        assert_non_black(tile, label=f"tile-{name}")
        assert_pixels_close(tile, first, atol=1e-4, label=f"tile-{name}-repeat")

    reference = batch()
    with no_datablock_leaks(label=f"preview-tiles-{count}"):
        rendered = benchmark(batch)
        seq.iter(verified)(zip((effect.record.__name__ for effect in effects), rendered, reference, strict=True))
        assert len(set(map(digest_array, rendered))) >= 2
    benchmark.extra_info["digest"] = digest_array(numpy.stack(rendered))
