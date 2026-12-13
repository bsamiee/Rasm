"""Darkroom effect tiles rendered at Blender's preview size over the preview surface, one effect per tile ranked across the optics, grade, formation, and finish phases."""

from collections import deque
from itertools import starmap, zip_longest
from types import SimpleNamespace

import bpy
import numpy
from numpy.typing import NDArray
import pytest

from rasm.blender_host.pixels import assert_non_black, assert_pixels_close
from rasm.blender_host.plugin import no_datablock_leaks
from rasm.testing import settled
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

_TILES = (pytest.param(4, id="tiles=4"), pytest.param(16, id="tiles=16"))

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("tiles", _TILES)
def test_preview_tiles(benchmark: BenchmarkFixture, darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, tiles: int) -> None:
    """Measures one batch of single-effect tiles through the catalog's tile renderer, each tile matching its untimed first render."""
    render, catalog = darkroom.render, darkroom.catalog
    effects = tuple(rank[0] for row in zip_longest(*(phase.ranked for phase in catalog.chain.phases)) for rank in row if rank)[:tiles]
    assert len(effects) == tiles
    records = tuple(render.Valued(structure=render.Entry(record=settled(effect.seeded(camera_scene)))) for effect in effects)
    side = bpy.app.render_preview_size

    def batch() -> tuple[NDArray[numpy.float32], ...]:
        return tuple(settled(catalog.tiles.rendered(darkroom.identity, record, side, camera_scene)) for record in records)

    def verified(name: str, tile: NDArray[numpy.float32], first: NDArray[numpy.float32]) -> None:
        assert tile.shape == (side, side, 4)
        assert_non_black(tile, label=f"tile-{name}")
        assert_pixels_close(tile, first, atol=1e-4, label=f"tile-{name}-repeat")

    reference = batch()
    with no_datablock_leaks(label=f"preview-tiles-{tiles}"):
        rendered = benchmark(batch)
        deque(starmap(verified, zip((effect.record.__name__ for effect in effects), rendered, reference, strict=True)), maxlen=0)
        assert len(set(map(digest_array, rendered))) >= 2
    benchmark.extra_info["digest"] = digest_array(numpy.stack(rendered))
