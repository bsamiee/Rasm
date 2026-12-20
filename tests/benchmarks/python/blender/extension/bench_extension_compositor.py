"""Compositor stacks: a layer stack of 1 or 32 layers read from and written into its node group, and an offered grade placed at its rank among a scene's entries."""

from functools import partial
import math
from typing import override

import bpy
from expression import Ok
import pytest

from rasm.addons.settings.attachments import Attachment
from rasm.blender_host.bench.scenes import digest_node_tree
from rasm.blender_host.plugin import Registered
from rasm.blender_host.telemetry import datablock_counts
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.order import Phase
from rasm.compositing.effects.records import CompositorRecord, Entry
from rasm.compositing.effects.registration import SceneEffects
from rasm.compositing.stacks.layers import LayerStack, RenderPass, StackLayer
from rasm.compositing.stacks.registration import LayerStacks, VIEW
from rasm.compositing.stacks.service import LayerStackService
from rasm.nodes.expressions.terms import Expr
from rasm.nodes.trees.editing import new_group
from rasm.records.faults import Outcome
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_ROUNDS = 30

# --- [MODELS] ---------------------------------------------------------------------------


class _Grade(CompositorRecord, frozen=True):
    """Scene-linear gain applied through Blender's Exposure node."""

    gain: float = 1.0

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        return Ok(Expr(kind=bpy.types.CompositorNodeExposure, inputs=(("Image", shell.color), ("Exposure", math.log2(self.gain))), socket="Image", socket_type=bpy.types.NodeSocketColor))


class _Finish(CompositorRecord, frozen=True):
    """Finish-phase singleton effect ranked after every grade."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        return Ok(shell.color)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _offered() -> SceneEffects:
    """Offers a repeatable grade followed by a finish singleton."""
    return SceneEffects(phases=(Phase(key="grade", members=(CompositorEffect(_Grade, pointwise=True),)), Phase(key="finish", members=((CompositorEffect(_Finish, pointwise=True),),))))


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(params=[pytest.param(1, id="layers=1"), pytest.param(32, id="layers=32")])
def stack(request: pytest.FixtureRequest, registered: Registered, scene: bpy.types.Scene) -> tuple[LayerStackService, bpy.types.NodeTree, LayerStack]:
    """Registers the stack's native storage without scheduling scene edits for the detached group."""
    offered = _offered()
    stacks = LayerStacks(rows=offered)
    layered = stacks.layered
    storage = Attachment(key=layered.key, form=layered.form, owner=layered.owner)
    service = settled(stacks.bound(registered((storage, VIEW))))
    view = scene.view_layers[0].name
    record = LayerStack(tuple(StackLayer(f"layer_{index}", f"Layer {index:02d}", RenderPass(layer=view), (Entry(_Grade(gain=1.0 + index * 0.05)),)) for index in range(1, request.param + 1)))
    return service, settled(new_group(bpy.types.CompositorNodeTree, "Layer Storage")), record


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
    write = partial(service.written, tree)
    empty = LayerStack()

    benchmark.pedantic(lambda: settled(write(record)), setup=lambda: settled(write(empty)), rounds=_ROUNDS, warmup_rounds=1)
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
    place = partial(offered.placed, active, scene)
    held = tuple(settled(place(grade, Entry(_Grade(gain=1.0 + index * 0.05)))).name for index in range(effects))
    last = settled(place(finish, Entry(_Finish()))).name
    retained = frozenset((*held, last))
    before = datablock_counts()
    record = Entry(_Grade(gain=0.5))

    def emptied() -> None:
        for name in (item.entry.name for item in offered.owned(active, scene) if item.entry.name not in retained):
            settled(offered.removed(active, scene, name))

    placed = benchmark.pedantic(lambda: settled(place(grade, record)).name, setup=emptied, rounds=_ROUNDS, warmup_rounds=1)
    names = tuple(item.entry.name for item in offered.owned(active, scene))
    assert names == (*held, placed, last)
    emptied()
    assert datablock_counts() == before
    benchmark.extra_info["digest"] = digest_bytes("\n".join(names).encode())
