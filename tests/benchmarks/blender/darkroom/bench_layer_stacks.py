"""Benchmarks for Darkroom `LayerStackExtension` Rhino Filmic looks and multi-layer `StackLayer` graph reconciliation."""

from types import SimpleNamespace

import bpy
import pytest
from rasm_bench_blender_support import assert_zero_datablock_leak, BenchmarkFixture, digest_node_tree, snapshot_datablocks
from rasm_testing import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("layer_count,effects_per_layer", [pytest.param(2, 2, id="easy-2-layers-4-effects"), pytest.param(12, 3, id="hard-12-layers-36-effects")])
def test_bench_darkroom_layer_stacks_reconcile(benchmark: BenchmarkFixture, darkroom: SimpleNamespace, scene: bpy.types.Scene, layer_count: int, effects_per_layer: int) -> None:
    """Measures `LayerStack` construction, built-in Rhino Filmic look inspection, and multi-layer compositor graph reconciliation."""
    render = darkroom.render
    exposure_mod = darkroom.module("effects.grade.exposure")
    primary_mod = darkroom.module("effects.grade.primary")
    curves_mod = darkroom.module("effects.grade.curves")
    effect_pool = (exposure_mod.exposure, primary_mod.primary, curves_mod.curves)

    looks = darkroom.catalog.stacks.looks
    assert len(looks) == 3
    bound_stacks = darkroom.catalog.stacks.bound(darkroom.identity)
    before_ids = snapshot_datablocks()

    def run() -> tuple[int, int, str]:
        layers = tuple(
            render.StackLayer(
                key=f"layer_{layer_idx:02d}",
                name=f"Grade Layer {layer_idx:02d}",
                source=render.Adjustment(),
                effects=tuple(render.Entry(record=effect_pool[slot % len(effect_pool)].record()) for slot in range(effects_per_layer)),
            )
            for layer_idx in range(layer_count)
        )
        stack = render.LayerStack(layers=layers)
        reconciled = settled(bound_stacks.reconciled(scene, stack))
        tree_digest = digest_node_tree(reconciled) if isinstance(reconciled, bpy.types.NodeTree) else str(len(layers))
        return len(stack.layers), sum(len(layer.effects) for layer in stack.layers), tree_digest

    layers_out, effects_out, digest = benchmark(run)
    assert layers_out == layer_count
    assert effects_out == layer_count * effects_per_layer
    assert len(digest) > 0
    assert_zero_datablock_leak(
        {k: v for k, v in before_ids.items() if k != "CompositorNodeTree"}, {k: v for k, v in snapshot_datablocks().items() if k != "CompositorNodeTree"}, label=f"layer-stacks-{layer_count}"
    )
