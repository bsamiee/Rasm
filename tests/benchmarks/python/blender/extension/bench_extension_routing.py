"""View layer pass routing of `rasm.blender.render`: the routing group reconciled into Render Layers and File Output nodes across view layers, finding it in place or widening it from diffuse to every pass."""

import datetime
from pathlib import Path

import bpy
from expression import Ok, Some
import pytest

from rasm.blender.data.rna.descriptors import written
from rasm.blender.render.layers.pass_files import FileSplit
from rasm.blender.render.layers.passes import Derived, Family
from rasm.blender.render.layers.routing import PassRouting, RoutingRow
from rasm.blender.render.outputs.paths import OutputPath, ScenePaths
from rasm.blender_host.bench.scenes import digest_node_tree
from rasm.blender_host.plugin import Registered
from rasm.blender_host.telemetry import datablock_counts
from rasm.testing.bench import BenchmarkFixture, counted
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.parametrize("layers", [pytest.param(1, id="layers=1"), pytest.param(8, id="layers=8")])

# --- [OPERATIONS] -----------------------------------------------------------------------


def _routed(routing: PassRouting, scene: bpy.types.Scene, /, *, wide: bool) -> None:
    """Routes every view layer's pass classes to the totals and derived passes given."""
    totals = set(Family.__members__) if wide else {Family.DIFFUSE.name}
    outputs = set(Derived.__members__) if wide else {Derived.DEPTH_MAP.name}
    for layer in scene.view_layers:
        held = routing.routing.struct(layer)
        held.split = FileSplit.CLASSES.name
        held.totals = totals
        held.derived = outputs


@pytest.fixture
def placed(registered: Registered, scene: bpy.types.Scene, render_output_dir: Path, layers: int) -> tuple[PassRouting, OutputPath, bpy.types.NodeTree]:
    """Binds routing, adds view layers up to `layers`, routes them, and places the scene's render path, which builds the routing group."""
    routing = settled(RoutingRow.bound(registered((ScenePaths(), RoutingRow()))))
    settled(written(scene.render, ("engine",), "CYCLES"))
    outputs = routing.pathed.attached.struct(scene)
    outputs.template = "{layer}/{pass}/{frame:4}"
    root = render_output_dir
    path = settled(OutputPath.of(outputs, scene, (root.as_posix(), root), Some(root / "shot_01.blend"), datetime.date(2026, 5, 1)))
    for index in range(1, layers):
        scene.view_layers.new(f"Layer {index:02d}")
    _routed(routing, scene, wide=False)
    settled(routing.placed(scene, path))
    return routing, path, routing.held(scene).value


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("wide", [pytest.param(False, id="passes=diffuse"), pytest.param(True, id="passes=every")])
def test_view_layer_routed(benchmark: BenchmarkFixture, scene: bpy.types.Scene, placed: tuple[PassRouting, OutputPath, bpy.types.NodeTree], layers: int, *, wide: bool) -> None:
    """Measures the reconciliation of a built routing group finding every view layer's passes and File Output nodes in place."""
    routing, path, tree = placed
    _routed(routing, scene, wide=wide)
    settled(routing.reconciled(scene, bpy.context, Ok(path)))
    built, before = digest_node_tree(tree), datablock_counts()

    def reconcile() -> object:
        return settled(routing.reconciled(scene, bpy.context, Ok(path)))

    benchmark(reconcile)
    assert sum(isinstance(node, bpy.types.CompositorNodeRLayers) for node in tree.nodes) == layers
    assert sum(isinstance(node, bpy.types.CompositorNodeOutputFile) for node in tree.nodes) >= layers
    assert all(layer.use_pass_z and layer.use_pass_diffuse_direct for layer in scene.view_layers)
    assert (digest_node_tree(tree), datablock_counts()) == (built, before)
    benchmark.extra_info |= {"digest": built, **counted(reconcile, calls=4)}


def test_view_layer_rerouted(benchmark: BenchmarkFixture, scene: bpy.types.Scene, placed: tuple[PassRouting, OutputPath, bpy.types.NodeTree]) -> None:
    """Measures the reconciliation widening every view layer's routing from diffuse to every pass, the diffuse routing reconciled again in setup."""
    routing, path, tree = placed
    narrow, before = digest_node_tree(tree), datablock_counts()

    def narrowed() -> None:
        _routed(routing, scene, wide=False)
        settled(routing.reconciled(scene, bpy.context, Ok(path)))
        _routed(routing, scene, wide=True)

    benchmark.pedantic(lambda: settled(routing.reconciled(scene, bpy.context, Ok(path))), setup=narrowed, rounds=30, warmup_rounds=1)
    wide = digest_node_tree(tree)
    assert wide != narrow
    assert all(layer.use_pass_z and layer.use_pass_diffuse_direct and layer.use_pass_glossy_direct for layer in scene.view_layers)
    _routed(routing, scene, wide=False)
    settled(routing.reconciled(scene, bpy.context, Ok(path)))
    assert (digest_node_tree(tree), datablock_counts()) == (narrow, before)
    benchmark.extra_info["digest"] = wide
