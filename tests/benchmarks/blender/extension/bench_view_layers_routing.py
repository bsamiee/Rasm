"""Benchmarks for `rasm_extension.render` `OfferedEffects` phase ordering, rival arbitration, and `LayerStack` reconciliation."""

from typing import override

import bpy
from expression import Ok, Some
import pytest
from rasm_bench_blender_support import assert_zero_datablock_leak, BenchmarkFixture, snapshot_datablocks
from rasm_blender_testing.plugin import Registered

from rasm_extension.nodes import Expr, Interface, Socket
from rasm_extension.render import CompositorEffect, CompositorRecord, Entry, GraphInputs, OfferedEffects, Phase, Toward
from rasm_records import Outcome
from rasm_testing import settled

# --- [MODELS] ---------------------------------------------------------------------------


class _BenchGrade(CompositorRecord, frozen=True):
    """Pointwise grade effect for offered-effects routing benchmarks."""

    gain: float = 1.0

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        return Ok(shell.color)


class _BenchOptics(CompositorRecord, frozen=True):
    """Optics-phase effect for offered-effects routing benchmarks."""

    strength: float = 0.5

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        return Ok(shell.color)


class _BenchFinish(CompositorRecord, frozen=True):
    """Finish-phase singleton effect for offered-effects routing benchmarks."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        return Ok(shell.color)


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("effect_count", [pytest.param(4, id="easy-4-effects"), pytest.param(24, id="hard-24-effects")])
def test_bench_offered_effects_place_reorder_and_query(benchmark: BenchmarkFixture, registered: Registered, scene: bpy.types.Scene, effect_count: int) -> None:
    """Measures `OfferedEffects.placed`, `moved`, and `owned` phase ordering across Easy (4) and Hard (24) stacks."""
    optics = CompositorEffect(record=_BenchOptics, pointwise=True)
    grade = CompositorEffect(record=_BenchGrade, interface=Interface(inputs=(Socket(key="tint", kind=bpy.types.NodeSocketColor, default_value=(1.0, 1.0, 1.0, 1.0)),)), pointwise=True)
    finish = CompositorEffect(record=_BenchFinish, pointwise=True)
    offered = OfferedEffects(phases=(Phase(key="optics", members=(optics,)), Phase(key="grade", members=(grade,)), Phase(key="finish", members=((finish,),))))
    active = registered((offered,))
    scene.render.use_compositing = True
    before_ids = snapshot_datablocks()

    def run() -> tuple[int, tuple[str, ...]]:
        placed_entries = [settled(offered.placed(active, scene, grade, Entry(record=_BenchGrade(gain=1.0 + index * 0.05)))) for index in range(effect_count)]
        settled(offered.placed(active, scene, optics, Entry(record=_BenchOptics(strength=0.25))))
        settled(offered.placed(active, scene, finish, Entry(record=_BenchFinish())))
        settled(offered.moved(active, scene, placed_entries[-1].name, Some(Toward.UP)))
        owned = offered.owned(active, scene)
        names = tuple(item.entry.name for item in owned)
        scene.compositor_effects.clear()
        return len(owned), names

    owned_count, names = benchmark(run)
    assert owned_count == effect_count + 2
    assert len(names) == owned_count
    assert_zero_datablock_leak(
        {k: v for k, v in before_ids.items() if k != "CompositorNodeTree"}, {k: v for k, v in snapshot_datablocks().items() if k != "CompositorNodeTree"}, label=f"view-layers-routing-{effect_count}"
    )
