"""Evaluated instance copies, mesh acquisition and release, and repeated surface queries."""

from functools import partial

import bpy
from expression import Some
from mathutils import Vector
import numpy
import pytest

from rasm.blender.data.ids.evaluation import hit, Instance, instances, meshed
from rasm.blender.data.rna.descriptors import written
from rasm.blender.nodes.sockets import new_group
from rasm.blender_host.bench.scenes import build_instanced_field, digest_scene_geometry
from rasm.blender_host.telemetry import datablock_counts
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_DOWN = Some(Vector((0.0, 0.0, -1.0)))
_ORIGINS = tuple(Vector((((index % 16) - 7.5) * 0.02, ((index // 16) - 7.5) * 0.02, 5.0)) for index in range(256))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _translations(copied: tuple[Instance, ...], /) -> tuple[tuple[int, tuple[float, ...]], ...]:
    """Returns each copied instance's original identity and world translation."""
    return tuple(sorted((instance.source.session_uid, tuple(row[3] for row in instance.matrix[:3])) for instance in copied))


def _located(objects: tuple[bpy.types.Object, ...], /) -> tuple[tuple[int, tuple[float, ...]], ...]:
    """Returns each original object's identity and transform."""
    return tuple(sorted((obj.session_uid, obj.location[:]) for obj in objects))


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

    assert _translations(benchmark(copy)) == _located(field)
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
def test_modifier_evaluated(benchmark: BenchmarkFixture, scene: bpy.types.Scene, *, first: bool) -> None:
    """Measures native subdivision evaluation on a connected mesh after enabling a fresh graph or tagging a reused one."""
    (target,) = build_instanced_field(scene, object_count=1, mesh_cuts=24)
    base = target.data
    view_layer = bpy.context.view_layer
    assert isinstance(base, bpy.types.Mesh)
    assert view_layer is not None
    tree = settled(new_group(bpy.types.GeometryNodeTree, "Subdivision"))
    geometry_in = tree.interface.new_socket(name="Geometry", in_out="INPUT")
    geometry_out = tree.interface.new_socket(name=geometry_in.name, in_out="OUTPUT")
    settled(written(geometry_in, ("socket_type",), bpy.types.NodeSocketGeometry.__name__))
    settled(written(geometry_out, ("socket_type",), bpy.types.NodeSocketGeometry.__name__))
    start = tree.nodes.new(bpy.types.NodeGroupInput.__name__)
    end = tree.nodes.new(bpy.types.NodeGroupOutput.__name__)
    subdivide = tree.nodes.new(bpy.types.GeometryNodeSubdivideMesh.__name__)
    level = subdivide.inputs["Level"]
    assert isinstance(level, bpy.types.NodeSocketInt)
    level.default_value = 2
    tree.links.new(start.outputs["Geometry"], subdivide.inputs["Mesh"])
    tree.links.new(subdivide.outputs["Mesh"], end.inputs["Geometry"])

    modifier = target.modifiers.new("Subdivision", "NODES")
    assert isinstance(modifier, bpy.types.NodesModifier)
    modifier.node_group = tree
    modifier.show_viewport = not first
    view_layer.update()

    def first_evaluation() -> None:
        modifier.show_viewport = False
        previous = modifier.node_group
        copied = tree.copy()
        assert isinstance(copied, bpy.types.GeometryNodeTree)
        modifier.node_group = copied
        match previous:
            case bpy.types.GeometryNodeTree() if previous != tree:
                bpy.data.node_groups.remove(previous)
            case _:
                pass
        view_layer.update()
        modifier.show_viewport = True
        target.update_tag(refresh={"DATA"})

    benchmark.pedantic(view_layer.update, setup=first_evaluation if first else lambda: target.update_tag(refresh={"DATA"}), rounds=15, warmup_rounds=1)
    evaluated = target.evaluated_get(bpy.context.evaluated_depsgraph_get()).data
    assert isinstance(evaluated, bpy.types.Mesh)
    assert len(evaluated.polygons) == len(base.polygons) * 3 * 4 ** (level.default_value - 1)
    vertices = numpy.empty((len(evaluated.vertices), 3), dtype=numpy.float32)
    evaluated.vertices.foreach_get("co", vertices.reshape(-1))
    benchmark.extra_info["digest"] = digest_array(vertices)
