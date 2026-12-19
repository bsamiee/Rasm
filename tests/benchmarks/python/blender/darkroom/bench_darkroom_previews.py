"""Darkroom effect tiles rendered at Blender's preview size over the preview surface, one effect per tile ranked across the optics, grade, formation, and finish phases."""

from collections.abc import Callable
from itertools import islice, zip_longest
from types import ModuleType

import bpy
from numpy import float32
from numpy.typing import NDArray
import pytest

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.render.compositor.catalog import OfferedEffects
from rasm.blender.render.previews.tiles import EffectTiles
from rasm.blender_host.telemetry import no_datablock_leaks
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, digest_bytes
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

TILES = (pytest.param(4, id="tiles=4"), pytest.param(16, id="tiles=16"))

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.usefixtures("sampler")
@pytest.mark.parametrize("count", TILES)
def test_preview_tiles(
    benchmark: BenchmarkFixture, installed: Callable[[str], ModuleType], identity: Identity, camera_scene: bpy.types.Scene, offered: OfferedEffects, tiles: EffectTiles, count: int
) -> None:
    """Measure a batch of warm thumbnail renders at Blender's native preview size."""
    effects = tuple(islice((rank[0] for row in zip_longest(*(phase.ranked for phase in offered.phases)) for rank in row if rank), count))
    assert len(effects) == count
    recipes = installed("rasm.blender.render.compositor.recipes")
    entry = installed("rasm.blender.render.compositor.effects").Entry
    records = tuple(recipes.Valued(entry(settled(effect.seeded(camera_scene)))) for effect in effects)
    side = bpy.app.render_preview_size

    def batch() -> tuple[NDArray[float32], ...]:
        return tuple(settled(tiles.rendered(identity, record, side, camera_scene)) for record in records)

    batch()
    with no_datablock_leaks(label=f"preview-tiles-{count}"):
        rendered = benchmark(batch)
    fingerprints = tuple(map(digest_array, rendered))
    assert len(set(fingerprints)) >= 2
    benchmark.extra_info["digest"] = digest_bytes("".join(fingerprints).encode())
