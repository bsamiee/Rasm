"""Compositor stacks of `rasm.blender.render`: a layer stack of 1 or 32 layers read from and written into its node group, and an offered grade placed at its rank among a scene's entries."""

from functools import partial
from typing import override

import bpy
from expression import Ok
from expression.collections import seq
import pytest

from rasm.blender.nodes.interface import Interface, Socket
from rasm.blender.nodes.terms import Expr
from rasm.blender.render.compositor.catalog import OfferedEffects, Phase
from rasm.blender.render.compositor.effects import CompositorEffect, CompositorRecord, Entry
from rasm.blender.render.compositor.inputs import GraphInputs
from rasm.blender.render.compositor.layers import LayerStack, RenderPass, StackLayer
from rasm.blender.render.compositor.stack_editor import LayerStackExtension
from rasm.blender.render.compositor.stacks import LayerStackService
from rasm.blender_host.bench.scenes import digest_node_tree
from rasm.blender_host.plugin import Registered
from rasm.blender_host.telemetry import datablock_counts
from rasm.records.faults import Outcome
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_ROUNDS = 30

# --- [MODELS] ---------------------------------------------------------------------------


class _Grade(CompositorRecord, frozen=True):
    """Pointwise grade effect a layer and a scene entry hold."""

    gain: float = 1.0

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        return Ok(shell.color)


class _Finish(CompositorRecord, frozen=True):
    """Finish-phase singleton effect ranked after every grade."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        return Ok(shell.color)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _offered() -> OfferedEffects:
    """Offers a pointwise grade with a tint input, then a finish singleton ranked after it."""
    grade = CompositorEffect(_Grade, interface=Interface(inputs=(Socket(key="tint", kind=bpy.types.NodeSocketColor, default_value=(1.0, 1.0, 1.0, 1.0)),)), pointwise=True)
    return OfferedEffects(phases=(Phase(key="grade", members=(grade,)), Phase(key="finish", members=((CompositorEffect(_Finish, pointwise=True),),))))


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(params=[pytest.param(1, id="layers=1"), pytest.param(32, id="layers=32")])
def stack(request: pytest.FixtureRequest, registered: Registered, scene: bpy.types.Scene) -> tuple[LayerStackService, bpy.types.NodeTree, LayerStack]:
    """Registers the stack extension over the offered effects and returns its service, the scene's empty head stack, and render pass layers each holding one grade of its own gain."""
    offered = _offered()
    extension = LayerStackExtension(rows=offered)
    service = settled(extension.bound(registered((offered, extension))))
    view = scene.view_layers[0].name
    record = LayerStack(tuple(StackLayer(f"layer_{index}", f"Layer {index:02d}", RenderPass(layer=view), (Entry(_Grade(gain=1.0 + index * 0.05)),)) for index in range(1, request.param + 1)))
    return service, settled(service.made(scene, bpy.context)), record


# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_layer_stack_read(benchmark: BenchmarkFixture, stack: tuple[LayerStackService, bpy.types.NodeTree, LayerStack]) -> None:
    """Measures the join of the layer rows with the structure the stack group stores under each row's key."""
    service, tree, record = stack
    settled(service.written(tree, record))
    digest, before = digest_node_tree(tree), datablock_counts()
    read = partial(service.read, tree)

    assert settled(benchmark(read)) == record
    assert (digest_node_tree(tree), datablock_counts()) == (digest, before)
    benchmark.extra_info |= {"digest": digest, **counted(read, calls=16)}


def test_layer_stack_written(benchmark: BenchmarkFixture, stack: tuple[LayerStackService, bpy.types.NodeTree, LayerStack]) -> None:
    """Measures the store of every layer's structure and the native row order of a full stack, the empty stack written in setup."""
    service, tree, record = stack
    before = datablock_counts()

    benchmark.pedantic(lambda: settled(service.written(tree, record)), setup=lambda: settled(service.written(tree, LayerStack())), rounds=_ROUNDS, warmup_rounds=1)
    assert settled(service.read(tree)) == record
    assert datablock_counts() == before
    benchmark.extra_info["digest"] = digest_node_tree(tree)


@pytest.mark.parametrize("effects", [pytest.param(4, id="effects=4"), pytest.param(24, id="effects=24")])
def test_offered_effects_placed(benchmark: BenchmarkFixture, registered: Registered, scene: bpy.types.Scene, effects: int) -> None:
    """Measures one grade placed at its rank behind `effects` grades and before a finish singleton, the grade of the previous round removed in setup."""
    offered = _offered()
    active = registered((offered,))
    grade, finish = offered.rows
    scene.render.use_compositing = True
    held = tuple(settled(offered.placed(active, scene, grade, Entry(_Grade(gain=1.0 + index * 0.05)))).name for index in range(effects))
    last = settled(offered.placed(active, scene, finish, Entry(_Finish()))).name
    retained = frozenset((*held, last))
    before = datablock_counts()

    def emptied() -> None:

        def remove(name: str, /) -> None:
            settled(offered.removed(active, scene, name))

        seq.iter(remove)(item.entry.name for item in offered.owned(active, scene) if item.entry.name not in retained)

    placed = benchmark.pedantic(lambda: settled(offered.placed(active, scene, grade, Entry(_Grade(gain=0.5)))).name, setup=emptied, rounds=_ROUNDS, warmup_rounds=1)
    names = tuple(item.entry.name for item in offered.owned(active, scene))
    assert names == (*held, placed, last)
    emptied()
    assert datablock_counts() == before
    benchmark.extra_info["digest"] = digest_bytes("\n".join(names).encode())
