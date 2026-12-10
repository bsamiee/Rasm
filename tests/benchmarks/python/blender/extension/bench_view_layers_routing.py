"""Benchmarks for `rasm_extension.render` `OfferedEffects` phase ordering, rival arbitration, and `LayerStack` reconciliation."""

from typing import override

import bpy
from expression import Ok, Some
import pytest

from rasm.blender_host.plugin import datablock_counts, Registered
from rasm.testing import settled
from rasm.testing.bench import BenchmarkFixture
from rasm_extension.data import Mark
from rasm_extension.nodes import Expr, Interface, Socket
from rasm_extension.render import CompositorEffect, CompositorRecord, Entry, GraphInputs, OfferedEffects, Phase, Toward
from rasm_records import Outcome

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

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
    grades = tuple(Entry(record=_BenchGrade(gain=1.0 + index * 0.05)) for index in range(effect_count))
    optics_entry = Entry(record=_BenchOptics(strength=0.25))
    finish_entry = Entry(record=_BenchFinish())

    initial_ids = datablock_counts()
    original = frozenset(block.session_uid for block in bpy.data.all_ids)
    warm = settled(offered.placed(active, scene, grade, grades[0]))
    settled(offered.removed(active, scene, warm.name))
    shared = tuple(block for block in bpy.data.all_ids if block.session_uid not in original)
    assert len(shared) <= 1
    assert all(isinstance(block, bpy.types.CompositorNodeTree) and block.users == 0 and Mark.read(active, block).map(lambda mark: mark.key).default_value("") == "mixback" for block in shared)
    before_ids = datablock_counts()
    assert before_ids == (dict(initial_ids) | {"CompositorNodeTree": initial_ids.get("CompositorNodeTree", 0) + len(shared)} if shared else initial_ids)

    def setup() -> None:
        for name in tuple(item.entry.name for item in offered.owned(active, scene)):
            settled(offered.removed(active, scene, name))
        assert datablock_counts() == before_ids

    def run() -> tuple[tuple[str, ...], str, str]:
        names = tuple(settled(offered.placed(active, scene, grade, entry)).name for entry in grades)
        settled(offered.placed(active, scene, optics, optics_entry))
        first_finish = settled(offered.placed(active, scene, finish, finish_entry)).name
        second_finish = settled(offered.placed(active, scene, finish, finish_entry)).name
        settled(offered.moved(active, scene, names[-1], Some(Toward.UP)))
        return names, first_finish, second_finish

    (names, first_finish, second_finish) = benchmark.pedantic(run, setup=setup, rounds=5, warmup_rounds=1, iterations=1)
    assert first_finish == second_finish
    owned = offered.owned(active, scene)
    assert tuple(item.row.kind for item in owned) == (optics.kind, *(grade.kind for _ in grades), finish.kind)
    assert tuple(item.entry.name for item in owned[1:-1]) == (*names[:-2], names[-1], names[-2])
    setup()
    assert datablock_counts() == before_ids
