"""Benchmarks for Darkroom catalog preview tile generation across 4-effect Easy and 16-effect multi-phase Hard batches."""

from types import SimpleNamespace

import bpy
import numpy as np
import pytest
from rasm_bench_blender_support import assert_non_black, assert_zero_datablock_leak, BenchmarkFixture, digest_array, snapshot_datablocks

from conftest import CompositorSampler

# --- [OPERATIONS] -----------------------------------------------------------------------


def _plate(size: int) -> np.ndarray:
    y = np.linspace(0.0, 1.0, size, dtype=np.float32)[:, None]
    x = np.linspace(0.0, 1.0, size, dtype=np.float32)[None, :]
    r = (0.12 + 0.85 * x).astype(np.float32)
    g = (0.10 + 0.75 * y).astype(np.float32)
    b = (0.08 + 0.65 * (1.0 - x)).astype(np.float32)
    a = np.ones((size, size), dtype=np.float32)
    return np.ascontiguousarray(np.stack((r, g, b, a), axis=-1), dtype=np.float32)


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("effect_count,tile_size", [pytest.param(4, 256, id="easy-4-tiles-256"), pytest.param(16, 512, id="hard-16-tiles-512")])
def test_bench_darkroom_preview_tiles_batch(benchmark: BenchmarkFixture, darkroom: SimpleNamespace, scene: bpy.types.Scene, sampler: CompositorSampler, effect_count: int, tile_size: int) -> None:
    """Measures sequential Darkroom catalog preview renders across Easy (4 x 256^2) and Hard (16 x 512^2) effect batches."""
    scene.render.compositor_device = "CPU"
    all_effects = tuple(row for phase in darkroom.catalog.chain.phases for rank in phase.ranked for row in rank)[:effect_count]
    entries = tuple(darkroom.place(scene, effect) for effect in all_effects)
    plate = _plate(tile_size)
    before_ids = snapshot_datablocks()

    def run() -> tuple[int, tuple[str, ...]]:
        digests: list[str] = []
        for entry in entries:
            rendered = sampler((entry,), plate)
            assert_non_black(rendered, label=f"tile-{entry.name}")
            digests.append(digest_array(rendered))
        return len(digests), tuple(digests)

    rendered_count, digests = benchmark(run)
    assert rendered_count == len(entries)
    assert len(set(digests)) >= 2
    assert_zero_datablock_leak(before_ids, snapshot_datablocks(), label=f"tiles-previews-{effect_count}")
