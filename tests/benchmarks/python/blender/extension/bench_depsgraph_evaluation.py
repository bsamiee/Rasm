"""Benchmarks for evaluated dependencies, copied instances, scoped meshes, and raycasts."""

from typing import Literal

import bpy
from expression import Some
from mathutils import Vector
import pytest

from rasm.blender_host.bench.scenes import build_instanced_field, digest_scene_geometry
from rasm.blender_host.plugin import datablock_counts
from rasm.testing import settled
from rasm.testing.bench import BenchmarkFixture
from rasm_extension.data import hit, instances, meshed

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("object_count,mesh_cuts", [pytest.param(100, 1, id="easy-100-instances"), pytest.param(5000, 8, id="hard-5000-instances")])
@pytest.mark.parametrize("method", ["reevaluate", "instances"])
def test_bench_depsgraph_re_evaluation_and_instances(benchmark: BenchmarkFixture, scene: bpy.types.Scene, object_count: int, mesh_cuts: int, method: Literal["reevaluate", "instances"]) -> None:
    """Measures hot depsgraph evaluation and copies of all instance transforms."""
    objects = build_instanced_field(scene, object_count=object_count, mesh_cuts=mesh_cuts)
    view_layer = bpy.context.view_layer
    assert view_layer is not None
    view_layer.update()
    before_ids = datablock_counts()
    initial = tuple(obj.location.copy() for obj in objects)
    offset = Vector((0.0, 0.0, 0.125))

    def setup() -> None:
        for obj, location in zip(objects, initial, strict=True):
            obj.location = location + offset if obj.location == location else location
            obj.update_tag()

    match method:
        case "reevaluate":
            benchmark.pedantic(view_layer.update, setup=setup, rounds=5, warmup_rounds=1, iterations=1)
            copied = instances(bpy.context.evaluated_depsgraph_get())
        case "instances":
            copied = benchmark(instances, bpy.context.evaluated_depsgraph_get())
    assert len(copied) == object_count
    assert {instance.source.name: tuple(row[3] for row in instance.matrix[:3]) for instance in copied} == {obj.name: obj.location[:] for obj in objects}
    assert datablock_counts() == before_ids
    benchmark.extra_info["digest"] = digest_scene_geometry(scene)


@pytest.mark.parametrize("mesh_cuts,rays", [pytest.param(2, 16, id="easy-subdiv2-16rays"), pytest.param(91, 256, id="hard-subdiv91-256rays")])
def test_bench_meshed_and_hit_raycasts(benchmark: BenchmarkFixture, scene: bpy.types.Scene, mesh_cuts: int, rays: int) -> None:
    """Measures evaluated mesh acquisition/teardown and raycasts over up to 50k vertices."""
    (target,) = build_instanced_field(scene, object_count=1, mesh_cuts=mesh_cuts)
    target.location = (0.0, 0.0, 0.0)
    assert bpy.context.view_layer is not None
    bpy.context.view_layer.update()
    depsgraph = bpy.context.evaluated_depsgraph_get()
    origins = tuple(Vector((((index % 16) - 7.5) * 0.02, ((index // 16) - 7.5) * 0.02, 5.0)) for index in range(rays))
    direction = Some(Vector((0.0, 0.0, -1.0)))
    before_ids = datablock_counts()
    original = target.data
    assert isinstance(original, bpy.types.Mesh)

    def run() -> tuple[int, tuple[float, ...]]:
        with meshed(target, depsgraph) as held:
            vert_count = len(settled(held).vertices)
        hits = tuple(found.location[2] for origin in origins for found in settled(hit(target, depsgraph, origin, 10.0, direction)).to_list())
        return vert_count, hits

    vert_count, hits = benchmark(run)
    assert vert_count == len(original.vertices) > 8
    assert hits == pytest.approx((0.2,) * rays, abs=1e-5)
    assert datablock_counts() == before_ids
