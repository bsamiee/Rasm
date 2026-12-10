"""Darkroom multi-layer compositor graph reconciliation and structural oracles."""

import bpy
from expression import Some
import pytest
from tests.benchmarks.python.blender.darkroom.conftest import DarkroomHost

from rasm.blender_host.bench.scenes import digest_node_tree
from rasm.blender_host.plugin import no_datablock_leaks
from rasm.testing import settled
from rasm.testing.bench import BenchmarkFixture

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("layer_count,effects_per_layer", [pytest.param(2, 2, id="easy-2-layers-4-effects"), pytest.param(12, 3, id="hard-12-layers-36-effects")])
def test_bench_darkroom_layer_stacks_reconcile(benchmark: BenchmarkFixture, darkroom: DarkroomHost, camera_scene: bpy.types.Scene, layer_count: int, effects_per_layer: int) -> None:
    """Measures steady-state reconciliation of a populated multi-layer stack."""
    render = darkroom.render
    effect_pool = (darkroom.catalog.exposure, darkroom.catalog.primary, darkroom.catalog.curves)
    layers = tuple(
        render.StackLayer(
            key=f"layer_{index:02d}",
            name=f"Grade Layer {index:02d}",
            source=render.Adjustment(),
            effects=tuple(render.Entry(record=effect_pool[slot % len(effect_pool)].record()) for slot in range(effects_per_layer)),
        )
        for index in range(layer_count)
    )
    stack = render.LayerStack(layers=layers)
    service = settled(darkroom.catalog.stacks.bound(darkroom.identity))
    tree = settled(service.made(camera_scene, bpy.context))
    settled(service.written(tree, stack))
    settled(service.reconciled(camera_scene, tree, bpy.context, record=Some(stack)))
    expected = digest_node_tree(tree)
    with no_datablock_leaks(label=f"layer-stacks-{layer_count}"):
        assert not benchmark(lambda: settled(service.reconciled(camera_scene, tree, bpy.context, record=Some(stack))))
        assert settled(service.read(tree)) == stack
        assert digest_node_tree(tree) == expected
        assert len(tree.nodes) > layer_count * effects_per_layer
        assert all(link.is_valid for link in tree.links)
    benchmark.extra_info["digest"] = expected
