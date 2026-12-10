"""Darkroom compositor preview tile batches sampled across catalog phases."""

from itertools import zip_longest
from types import SimpleNamespace

import bpy
import numpy as np
import numpy.typing as npt
import pytest

from rasm.blender_host.bench.devices import configure_cycles_cpu
from rasm.blender_host.pixels import assert_non_black
from rasm.blender_host.plugin import no_datablock_leaks, PreviewSampler
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("effect_count,tile_size", [pytest.param(4, 256, id="easy-4-tiles-256"), pytest.param(16, 512, id="hard-16-tiles-512")])
def test_bench_darkroom_preview_tiles_batch(benchmark: BenchmarkFixture, darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, sampler: PreviewSampler, effect_count: int, tile_size: int) -> None:
    """Measures sequential catalog previews across the optics, grade, formation, and finish phases."""
    configure_cycles_cpu(camera_scene)
    sampler.device("CPU")
    ranks = zip_longest(*(phase.ranked for phase in darkroom.catalog.chain.phases))
    effects = tuple(rank[0] for row in ranks for rank in row if rank)[:effect_count]
    assert len(effects) == effect_count
    entries = tuple(darkroom.place(camera_scene, effect) for effect in effects)
    assert len({entry.name for entry in entries}) == effect_count
    plate = synthetic_hdr_grid(tile_size, tile_size, channels=4, seed=42)

    def run() -> tuple[npt.NDArray[np.float32], ...]:
        return tuple(sampler((entry,), plate) for entry in entries)

    reference = tuple(map(digest_array, run()))
    with no_datablock_leaks(label=f"tiles-previews-{effect_count}"):
        rendered = benchmark(run)
        for entry, tile in zip(entries, rendered, strict=True):
            assert tile.shape == plate.shape
            assert_non_black(tile, label=f"tile-{entry.name}")
        digests = tuple(map(digest_array, rendered))
        assert digests == reference
        assert len(set(digests)) >= 2
    benchmark.extra_info["digest"] = digest_array(np.stack(rendered))
