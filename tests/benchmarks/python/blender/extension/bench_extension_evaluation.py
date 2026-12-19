"""Evaluated instance copies, mesh acquisition and release, and repeated surface queries."""

from functools import partial

import bpy
from expression import Some
from mathutils import Vector
import pytest

from rasm.blender.data.ids.evaluation import hit, Instance, instances, meshed
from rasm.blender_host.bench.scenes import build_instanced_field, digest_scene_geometry
from rasm.blender_host.telemetry import datablock_counts
from rasm.testing.bench import BenchmarkFixture, counted
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_DOWN = Some(Vector((0.0, 0.0, -1.0)))
_ORIGINS = tuple(Vector((((index % 16) - 7.5) * 0.02, ((index // 16) - 7.5) * 0.02, 5.0)) for index in range(256))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _translations(copied: tuple[Instance, ...], /) -> tuple[tuple[str, tuple[float, ...]], ...]:
    """Returns the measured instances' names and world translations in name order."""
    return tuple(sorted((instance.source.name, tuple(row[3] for row in instance.matrix[:3])) for instance in copied))


def _located(objects: tuple[bpy.types.Object, ...], /) -> tuple[tuple[str, tuple[float, ...]], ...]:
    """Returns each object's name with its location in name order, the oracle of its evaluated instance."""
    return tuple(sorted((obj.name, obj.location[:]) for obj in objects))


def _vertices(target: bpy.types.Object, depsgraph: bpy.types.Depsgraph, /) -> int:
    """Counts the evaluated mesh's vertices inside its scope."""
    with meshed(target, depsgraph) as held:
        return len(settled(held).vertices)


def _heights(target: bpy.types.Object, depsgraph: bpy.types.Depsgraph, /) -> tuple[float, ...]:
    """Casts each ray down onto the object and returns the heights of its hits."""
    return tuple(found.location[2] for origin in _ORIGINS for found in settled(hit(target, depsgraph, origin, 10.0, _DOWN)).to_list())


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(params=[pytest.param((100, 1), id="objects=100"), pytest.param((5000, 8), id="objects=5000")])
def field(request: pytest.FixtureRequest, scene: bpy.types.Scene) -> tuple[bpy.types.Object, ...]:
    """Builds and evaluates the instanced field of a case."""
    objects, cuts = request.param
    built = build_instanced_field(scene, object_count=objects, mesh_cuts=cuts)
    bpy.context.evaluated_depsgraph_get()
    return built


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
