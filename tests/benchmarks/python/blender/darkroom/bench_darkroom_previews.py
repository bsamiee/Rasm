"""Darkroom effect tiles rendered at Blender's preview size over the preview surface, one effect per tile ranked across the optics, grade, formation, and finish phases."""

from itertools import islice, zip_longest
from types import SimpleNamespace

import bpy
from expression.collections import seq
import numpy
from numpy.typing import NDArray
import pytest

from rasm.blender.render.compositor.catalog import OfferedEffects
from rasm.blender_host.pixels import assert_non_black, assert_pixels_close
from rasm.blender_host.telemetry import no_datablock_leaks
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

TILES = (pytest.param(4, id="tiles=4"), pytest.param(16, id="tiles=16"))

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.usefixtures("sampler")
@pytest.mark.parametrize("tiles", TILES)
def test_preview_tiles(benchmark: BenchmarkFixture, darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, tiles: int) -> None:
    """Measures one batch of single-effect tiles through the catalog's tile renderer, each tile matching its untimed first render."""
    offered: OfferedEffects = darkroom.chain.rows
    effects = tuple(islice((rank[0] for row in zip_longest(*(phase.ranked for phase in offered.phases)) for rank in row if rank), tiles))
    assert len(effects) == tiles
    records = tuple(darkroom.recipes.Valued(darkroom.effects.Entry(settled(effect.seeded(camera_scene)))) for effect in effects)
    side = bpy.app.render_preview_size

    def batch() -> tuple[NDArray[numpy.float32], ...]:
        return tuple(settled(darkroom.chain.tiles.rendered(darkroom.identity, record, side, camera_scene)) for record in records)

    def verified(sample: tuple[str, NDArray[numpy.float32], NDArray[numpy.float32]]) -> None:
        name, tile, first = sample
        assert tile.shape == (side, side, 4)
        assert_non_black(tile, label=f"tile-{name}")
        assert_pixels_close(tile, first, atol=1e-4, label=f"tile-{name}-repeat")

    reference = batch()
    with no_datablock_leaks(label=f"preview-tiles-{tiles}"):
        rendered = benchmark(batch)
        seq.iter(verified)(zip((effect.record.__name__ for effect in effects), rendered, reference, strict=True))
        assert len(set(map(digest_array, rendered))) >= 2
    benchmark.extra_info["digest"] = digest_array(numpy.stack(rendered))
