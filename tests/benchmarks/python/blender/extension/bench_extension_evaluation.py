"""Depsgraph evaluation of `rasm.blender.data`: tagged objects evaluated, evaluated instances copied, the evaluated mesh scope, and raycasts onto a surface whose BVH a geometry edit dropped or kept."""

from collections import deque
from collections.abc import Callable
from functools import partial
from itertools import starmap

import bpy
from expression import Some
from mathutils import Matrix, Vector
import pytest

from rasm.blender.data import hit, instances, meshed
from rasm.blender_host.bench.scenes import build_instanced_field, digest_scene_geometry
from rasm.blender_host.plugin import datablock_counts
from rasm.testing import settled
from rasm.testing.bench import BenchmarkFixture, counted

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

_ROUNDS = 30
_STEP = Vector((0.0, 0.0, 0.125))
_DOWN = Some(Vector((0.0, 0.0, -1.0)))
_ORIGINS = tuple(Vector((((index % 16) - 7.5) * 0.02, ((index // 16) - 7.5) * 0.02, 5.0)) for index in range(256))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _tagged(objects: tuple[bpy.types.Object, ...], rest: tuple[Vector, ...], /) -> None:
    """Moves each object one step off its rest location, or back onto it, and tags it for evaluation."""

    def tagged(obj: bpy.types.Object, location: Vector) -> None:
        obj.location = location + _STEP if obj.location == location else location
        obj.update_tag()

    deque(starmap(tagged, zip(objects, rest, strict=True)), maxlen=0)


def _translations(depsgraph: bpy.types.Depsgraph, /) -> tuple[tuple[str, tuple[float, ...]], ...]:
    """Copies every evaluated instance and returns each source's name with the translation of its world matrix, in name order."""
    return tuple(sorted((instance.source.name, tuple(row[3] for row in instance.matrix[:3])) for instance in instances(depsgraph)))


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


def test_view_layer_update(benchmark: BenchmarkFixture, scene: bpy.types.Scene, field: tuple[bpy.types.Object, ...]) -> None:
    """Measures depsgraph evaluation of every object with the extension's update handlers held, each object moved and tagged in setup."""
    before = datablock_counts()

    benchmark.pedantic(scene.view_layers[0].update, setup=partial(_tagged, field, tuple(obj.location.copy() for obj in field)), rounds=_ROUNDS, warmup_rounds=2)
    assert _translations(bpy.context.evaluated_depsgraph_get()) == _located(field)
    assert datablock_counts() == before
    benchmark.extra_info["digest"] = digest_scene_geometry(scene)


def test_instances(benchmark: BenchmarkFixture, scene: bpy.types.Scene, field: tuple[bpy.types.Object, ...]) -> None:
    """Measures the copy of every evaluated instance with its world matrix."""
    depsgraph = bpy.context.evaluated_depsgraph_get()
    before = datablock_counts()
    copy = partial(instances, depsgraph)

    assert benchmark(copy) == instances(depsgraph)
    assert _translations(depsgraph) == _located(field)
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


@pytest.mark.parametrize("edit", [pytest.param(lambda _: None, id="bvh=warm"), pytest.param(lambda mesh: mesh.transform(Matrix()), id="bvh=cold")])
def test_hit(benchmark: BenchmarkFixture, scene: bpy.types.Scene, edit: Callable[[bpy.types.Mesh], None]) -> None:
    """Measures 256 raycasts onto a 50,786-vertex surface, its positions retagged by an identity transform in setup for the cold case, which drops the surface's BVH."""
    (target,) = build_instanced_field(scene, object_count=1, mesh_cuts=91)
    mesh = target.data
    assert isinstance(mesh, bpy.types.Mesh)
    depsgraph = bpy.context.evaluated_depsgraph_get()
    before = datablock_counts()

    def evaluated() -> None:
        edit(mesh)
        depsgraph.update()

    assert benchmark.pedantic(partial(_heights, target, depsgraph), setup=evaluated, rounds=_ROUNDS, warmup_rounds=1) == pytest.approx((0.2,) * len(_ORIGINS), abs=1e-5)
    assert datablock_counts() == before
    benchmark.extra_info["digest"] = digest_scene_geometry(scene)
