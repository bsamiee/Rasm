"""Benchmarks for `rasm_extension.data` depsgraph evaluation (`view_layer.update`, `instances`, `meshed`, and `hit` raycasts)."""

import bpy
from expression import Some
from mathutils import Vector
import pytest
from rasm_bench_blender_support import assert_zero_datablock_leak, BenchmarkFixture, build_instanced_field, digest_scene_geometry, snapshot_datablocks

from rasm_extension.data import hit, instances, meshed
from rasm_testing import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("object_count,mesh_cuts", [pytest.param(50, 1, id="easy-50-instances"), pytest.param(1500, 4, id="hard-1500-instances")])
def test_bench_depsgraph_re_evaluation_and_instances(benchmark: BenchmarkFixture, scene: bpy.types.Scene, object_count: int, mesh_cuts: int) -> None:
    """Measures hot depsgraph re-evaluation + `instances(depsgraph)` copy after flushing initial lazy setup."""
    objects = build_instanced_field(scene, object_count=object_count, mesh_cuts=mesh_cuts)
    view_layer = bpy.context.view_layer
    assert view_layer is not None
    view_layer.update()
    before_ids = snapshot_datablocks()

    def run() -> int:
        for obj in objects[: min(32, len(objects))]:
            obj.location.z += 0.01
            obj.update_tag()
        view_layer.update()
        depsgraph = bpy.context.evaluated_depsgraph_get()
        copied = instances(depsgraph)
        return len(copied)

    instance_count = benchmark(run)
    assert instance_count >= object_count
    assert len(digest_scene_geometry(scene)) == 16
    assert_zero_datablock_leak(before_ids, snapshot_datablocks(), label=f"depsgraph-{object_count}")


@pytest.mark.parametrize("mesh_cuts,rays", [pytest.param(2, 16, id="easy-subdiv2-16rays"), pytest.param(8, 256, id="hard-subdiv8-256rays")])
def test_bench_meshed_and_hit_raycasts(benchmark: BenchmarkFixture, scene: bpy.types.Scene, mesh_cuts: int, rays: int) -> None:
    """Measures evaluated `meshed` acquisition/teardown and batch `hit` raycasts over subdivided BMesh geometry."""
    (target,) = build_instanced_field(scene, object_count=1, mesh_cuts=mesh_cuts)
    target.location = (0.0, 0.0, 0.0)
    assert bpy.context.view_layer is not None
    bpy.context.view_layer.update()
    depsgraph = bpy.context.evaluated_depsgraph_get()
    origins = tuple(Vector((((index % 16) - 7.5) * 0.02, ((index // 16) - 7.5) * 0.02, 5.0)) for index in range(rays))
    direction = Some(Vector((0.0, 0.0, -1.0)))
    before_ids = snapshot_datablocks()

    def run() -> tuple[int, int]:
        with meshed(target, depsgraph) as held:
            mesh = settled(held)
            vert_count = len(mesh.vertices)
        hits = sum(1 for origin in origins if settled(hit(target, depsgraph, origin, 10.0, direction)).is_some())
        return vert_count, hits

    vert_count, hit_count = benchmark(run)
    assert vert_count > 8
    assert hit_count > 0
    assert_zero_datablock_leak(before_ids, snapshot_datablocks(), label=f"meshed-hit-{mesh_cuts}")
