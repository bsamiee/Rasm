"""Darkroom layer stacks rebuilt into their compositor group: a stack edited by one effect reconciled from the stack before it, and an unchanged stack reconciled over itself."""

from functools import partial
from types import SimpleNamespace

import bpy
import pytest

from rasm.blender.render import LayerStack
from rasm.blender_host.bench.scenes import digest_node_tree
from rasm.blender_host.plugin import no_datablock_leaks
from rasm.testing import settled
from rasm.testing.bench import BenchmarkFixture

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

_LAYERS = (pytest.param(2, id="layers=2"), pytest.param(12, id="layers=12"))
_EDITS = (pytest.param(0, id="edit=none"), pytest.param(1, id="edit=effect"))

# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


@pytest.mark.parametrize("removed", _EDITS)
@pytest.mark.parametrize("layers", _LAYERS)
def test_layer_stacks_reconciled(benchmark: BenchmarkFixture, darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, layers: int, removed: int) -> None:
    """Measures one stack rebuild into its compositor group, the stack before it rebuilt in setup, the group matching the one the same rebuild leaves untimed."""
    render, catalog = darkroom.render, darkroom.catalog
    effects = tuple(render.Entry(record=effect.record()) for effect in (catalog.exposure, catalog.primary, catalog.curves))

    def stacked(trimmed: int, /) -> LayerStack:
        return render.LayerStack(
            layers=tuple(
                render.StackLayer(
                    key=f"layer_{index:02d}",
                    name=f"Grade Layer {index:02d}",
                    source=render.Adjustment(),
                    effects=effects[: len(effects) - trimmed] if index == layers - 1 else effects,
                )
                for index in range(layers)
            )
        )

    service = settled(catalog.stacks.bound(darkroom.identity))
    tree = settled(service.made(camera_scene, bpy.context))

    def rebuilt(stack: LayerStack, /) -> None:
        settled(service.rebuilt(camera_scene, tree, stack, bpy.context))

    before, after = stacked(0), stacked(removed)
    rebuilt(before)
    rebuilt(after)
    expected = digest_node_tree(tree)
    with no_datablock_leaks(label=f"layer-stacks-{layers}"):
        benchmark.pedantic(rebuilt, args=(after,), setup=partial(rebuilt, before), rounds=30, warmup_rounds=1)
        assert settled(service.read(tree)) == after
        assert digest_node_tree(tree) == expected
        assert len(tree.nodes) > layers * len(effects)
        assert all(link.is_valid for link in tree.links)
    benchmark.extra_info["digest"] = expected
