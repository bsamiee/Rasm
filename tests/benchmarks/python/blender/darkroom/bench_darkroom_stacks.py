"""Darkroom layer stacks rebuilt into their compositor group: a stack edited by one effect reconciled from the stack before it, and an unchanged stack reconciled over itself."""

import bpy
from expression import NOTHING, Ok, Option, Some
import pytest

from rasm.blender.render.compositor.catalog import OfferedEffects
from rasm.blender.render.compositor.layers import LayerStack
from rasm.blender.render.compositor.stacks import LayerStackService
from rasm.blender_host.bench.scenes import digest_node_tree
from rasm.blender_host.plugin import Installed
from rasm.blender_host.telemetry import no_datablock_leaks
from rasm.testing.bench import BenchmarkFixture
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

LAYERS = (pytest.param(2, id="layers=2"), pytest.param(12, id="layers=12"))
EDITS = (pytest.param(0, id="edit=none"), pytest.param(1, id="edit=effect"))

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("removed", EDITS)
@pytest.mark.parametrize("layers", LAYERS)
def test_layer_stacks_reconciled(
    benchmark: BenchmarkFixture, installed: Installed, camera_scene: bpy.types.Scene, offered: OfferedEffects, stacks: LayerStackService, layers: int, removed: int
) -> None:
    """Measures one stack rebuild into its compositor group, the stack before it rebuilt in setup, the group matching the one the same rebuild leaves untimed."""
    model = installed("rasm.blender.render.compositor.layers")
    entry = installed("rasm.blender.render.compositor.effects").Entry
    effects = tuple(entry(offered.keyed[key].record()) for key in ("exposure", "primary", "curves"))

    tree = settled(stacks.made(camera_scene, bpy.context))

    def rebuilt(stack: Option[LayerStack] = NOTHING, /) -> None:
        settled(stacks.reconciled(camera_scene, tree, bpy.context, record=stack))

    before = model.LayerStack(tuple(model.StackLayer(f"layer_{index:02d}", f"Grade Layer {index:02d}", model.Adjustment(), effects) for index in range(layers)))
    target = model.StackTarget(layer=layers - 1, entry=len(effects) - 1)
    after = settled(before.edited(model.Edit.REMOVE, target, Ok))[0] if removed else before

    def reset() -> None:
        rebuilt(Some(before))

    edit = (Some(after),) if removed else ()
    reset()
    rebuilt(*edit)
    expected = digest_node_tree(tree)
    with no_datablock_leaks(label=f"layer-stacks-{layers}"):
        benchmark.pedantic(rebuilt, args=edit, setup=reset if removed else None, rounds=30, warmup_rounds=1)
        assert settled(stacks.read(tree)) == after
        assert digest_node_tree(tree) == expected
        assert len(tree.nodes) > layers * len(effects)
        assert all(link.is_valid for link in tree.links)
    benchmark.extra_info["digest"] = expected
