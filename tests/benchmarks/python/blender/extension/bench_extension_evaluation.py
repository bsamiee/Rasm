"""Evaluated instance copies, mesh acquisition and release, and repeated surface queries."""

from functools import partial
from itertools import product

import bpy
from expression import Some
from mathutils import Vector
import pytest

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.bench.scenes import build_instanced_field, digest_scene_geometry
from rasm.blender_host.telemetry import datablock_counts
from rasm.datablocks.evaluation.depsgraph import evaluated_depsgraph, Instance, instances
from rasm.datablocks.evaluation.geometry import geometry
from rasm.datablocks.evaluation.meshes import hit, meshed
from rasm.nodes.expressions.placement import group_input
from rasm.nodes.expressions.terms import Expr
from rasm.nodes.graphs.groups import build_group
from rasm.nodes.graphs.topology import RESULT
from rasm.nodes.interfaces.declarations import Interface
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.trees.reconciliation import install_group
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_DOWN = Some(Vector((0.0, 0.0, -1.0)))
_ORIGINS = tuple(Vector(((column - 7.5) * 0.02, (row - 7.5) * 0.02, 5.0)) for row, column in product(range(16), repeat=2))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _translations(copied: tuple[Instance, ...], /) -> tuple[tuple[int, tuple[float, ...]], ...]:
    """Returns each copied instance's original identity and world translation."""
    return tuple(sorted((instance.source.session_uid, tuple(row[3] for row in instance.matrix[:3])) for instance in copied))


def _vertices(target: bpy.types.Object, depsgraph: bpy.types.Depsgraph, /) -> int:
    """Counts the evaluated mesh's vertices inside its scope."""
    with meshed(target, depsgraph) as held:
        return len(settled(held).vertices)


def _heights(target: bpy.types.Object, depsgraph: bpy.types.Depsgraph, /) -> tuple[float, ...]:
    """Casts each ray down onto the object and returns the heights of its hits."""
    return tuple(found.location[2] for origin in _ORIGINS for found in settled(hit(target, depsgraph, origin, 10.0, _DOWN)).to_list())


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(params=[pytest.param(100, id="objects=100"), pytest.param(5000, id="objects=5000")])
def field(request: pytest.FixtureRequest, scene: bpy.types.Scene) -> tuple[bpy.types.Object, ...]:
    """Builds the instanced field for one evaluation workload."""
    count: int = request.param
    return build_instanced_field(scene, object_count=count, mesh_cuts=1)


# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_instances(benchmark: BenchmarkFixture, scene: bpy.types.Scene, field: tuple[bpy.types.Object, ...]) -> None:
    """Measures the copy of every evaluated instance with its world matrix."""
    depsgraph = bpy.context.evaluated_depsgraph_get()
    before = datablock_counts()
    copy = partial(instances, depsgraph)

    assert _translations(benchmark(copy)) == tuple(sorted((obj.session_uid, obj.location[:]) for obj in field))
    assert datablock_counts() == before
    benchmark.extra_info |= {"digest": digest_scene_geometry(scene), **counted(copy, calls=8)}


@pytest.mark.parametrize("cuts", [pytest.param(2, id="cuts=2"), pytest.param(91, id="cuts=91")])
def test_meshed(benchmark: BenchmarkFixture, scene: bpy.types.Scene, cuts: int) -> None:
    """Measures the evaluated mesh scope with its release over a mesh of 56 or 50,786 vertices."""
    (target,) = build_instanced_field(scene, object_count=1, mesh_cuts=cuts)
    mesh = target.data
    assert isinstance(mesh, bpy.types.Mesh)
    before = datablock_counts()
    scoped = partial(_vertices, target, bpy.context.evaluated_depsgraph_get())

    assert benchmark(scoped) == len(mesh.vertices)
    assert datablock_counts() == before
    benchmark.extra_info |= {"digest": digest_scene_geometry(scene), **counted(scoped, calls=8)}


def test_hit(benchmark: BenchmarkFixture, scene: bpy.types.Scene) -> None:
    """Measures repeated raycasts onto one evaluated surface with a known height."""
    (target,) = build_instanced_field(scene, object_count=1, mesh_cuts=91)
    depsgraph = bpy.context.evaluated_depsgraph_get()
    before = datablock_counts()

    assert benchmark(_heights, target, depsgraph) == pytest.approx((0.2,) * len(_ORIGINS), abs=1e-5)
    assert datablock_counts() == before
    benchmark.extra_info["digest"] = digest_scene_geometry(scene)


@pytest.mark.parametrize("first", [pytest.param(True, id="evaluation=first"), pytest.param(False, id="evaluation=dirty")])
def test_modifier_evaluated(benchmark: BenchmarkFixture, identity: Identity, scene: bpy.types.Scene, *, first: bool) -> None:
    """Measures graph acquisition after enabling a fresh subdivision modifier or editing its source mesh."""
    (target,) = build_instanced_field(scene, object_count=1, mesh_cuts=24)
    base = target.data
    view_layer = bpy.context.view_layer
    assert isinstance(base, bpy.types.Mesh)
    assert view_layer is not None
    level = 2
    kind = bpy.types.NodeSocketGeometry
    mesh_input = Socket(key="source", name="Geometry", kind=kind)
    output = Socket(key=RESULT, name="Geometry", kind=kind)
    subdivision = Expr.of(bpy.types.GeometryNodeSubdivideMesh, group_input(mesh_input.key, kind), level, socket="Mesh", socket_type=kind)
    group = settled(build_group("subdivision", Interface(inputs=(mesh_input,), outputs=(output,)), {output.key: subdivision}, bpy.types.GeometryNodeTree))
    tree = settled(install_group(group, identity.manifest.id))
    assert isinstance(tree, bpy.types.GeometryNodeTree)

    modifier = target.modifiers.new("Subdivision", "NODES")
    assert isinstance(modifier, bpy.types.NodesModifier)
    source = tree.copy() if first else tree
    assert isinstance(source, bpy.types.GeometryNodeTree)
    modifier.node_group = source
    modifier.show_viewport = not first
    view_layer.update()

    def first_evaluation() -> None:
        previous = modifier.node_group
        modifier.show_viewport = False
        copied = tree.copy()
        assert isinstance(copied, bpy.types.GeometryNodeTree)
        modifier.node_group = copied
        assert previous is not None
        bpy.data.node_groups.remove(previous)
        view_layer.update()
        modifier.show_viewport = True

    def dirty_evaluation() -> None:
        base.vertices[0].co.z = -base.vertices[0].co.z
        base.update()

    depsgraph = settled(benchmark.pedantic(partial(evaluated_depsgraph, view_layer), setup=first_evaluation if first else dirty_evaluation, rounds=15, warmup_rounds=1))
    mesh = settled(geometry(target, depsgraph, point_attributes=None, instance_attributes=None)).mesh
    assert mesh is not None
    assert len(mesh.face_offsets) - 1 == len(base.polygons) * 3 * 4 ** (level - 1)
    benchmark.extra_info["digest"] = digest_array(mesh.positions)
