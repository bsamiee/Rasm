"""Benchmarks for Blender memfile undo/redo and warm .blend save/reload I/O."""

from collections.abc import Set as AbstractSet
from pathlib import Path

import bpy
from mathutils import Matrix
import pytest

from rasm.blender_host.bench.scenes import build_instanced_field, digest_scene_geometry
from rasm.blender_host.plugin import datablock_counts
from rasm.testing.bench import BenchmarkFixture

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("object_count,mesh_cuts,idprop_count", [pytest.param(100, 1, 500, id="easy-100-objs-500-idprops"), pytest.param(5000, 91, 100_000, id="hard-5000-objs-100k-idprops")])
def test_bench_memfile_undo_redo_cycles(benchmark: BenchmarkFixture, scene: bpy.types.Scene, object_count: int, mesh_cuts: int, idprop_count: int) -> None:
    """Measures five memfile push/undo/redo cycles touching transforms, geometry, and IDProperties."""
    object_names = tuple(obj.name for obj in build_instanced_field(scene, object_count=object_count, mesh_cuts=mesh_cuts, idprop_count=idprop_count))
    mesh = bpy.data.objects[object_names[0]].data
    assert isinstance(mesh, bpy.types.Mesh)
    mesh_name = mesh.name
    expected_digest = digest_scene_geometry(scene)
    before_ids = datablock_counts()
    translation = Matrix.Translation((0.0, 0.0, 0.125))
    assert bpy.ops.ed.undo_push(message="Initial bench state") == {"FINISHED"}
    initial_undo = bpy.app.memory_usage_undo()

    def push(step: int) -> AbstractSet[str]:
        obj = bpy.data.objects[object_names[step]]
        obj.location.x += 0.5
        live_mesh = bpy.data.meshes[mesh_name]
        live_mesh.transform(translation)
        live_mesh.update()
        bpy.data.objects[object_names[0]]["bench_payload"][f"k{step:05d}"] = float(step + 10)
        return bpy.ops.ed.undo_push(message=f"Step {step}")

    def run() -> tuple[AbstractSet[str], ...]:
        pushed = tuple(push(step) for step in range(5))
        undo = tuple(bpy.ops.ed.undo() for _ in range(5))
        redo = tuple(bpy.ops.ed.redo() for _ in range(5))
        reset = tuple(bpy.ops.ed.undo() for _ in range(5))
        return (*pushed, *undo, *redo, *reset)

    statuses = benchmark.pedantic(run, rounds=3, iterations=1)
    peak = bpy.app.memory_usage_undo()
    current = bpy.context.scene
    assert current is not None
    assert all(status == {"FINISHED"} for status in statuses)
    assert peak > initial_undo
    assert digest_scene_geometry(current) == expected_digest
    assert tuple(bpy.data.objects[object_names[0]]["bench_payload"][f"k{step:05d}"] for step in range(5)) == tuple(step * 1.25 for step in range(5))
    assert datablock_counts() == before_ids
    benchmark.extra_info.update(undo_growth_bytes=peak - initial_undo, digest=expected_digest)


@pytest.mark.parametrize("object_count,mesh_cuts", [pytest.param(100, 1, id="easy-100-objs"), pytest.param(5000, 8, id="hard-5000-objs")])
def test_bench_blend_save(benchmark: BenchmarkFixture, scene: bpy.types.Scene, tmp_path: Path, object_count: int, mesh_cuts: int) -> None:
    """Measures .blend writes without including readback or scene construction."""
    build_instanced_field(scene, object_count=object_count, mesh_cuts=mesh_cuts)
    expected_digest = digest_scene_geometry(scene)
    before_ids = datablock_counts()
    blend_path = tmp_path / "bench.blend"
    assert benchmark(bpy.ops.wm.save_as_mainfile, filepath=str(blend_path), copy=True) == {"FINISHED"}
    assert datablock_counts() == before_ids
    assert bpy.ops.wm.open_mainfile(filepath=str(blend_path)) == {"FINISHED"}
    loaded = bpy.context.scene
    assert loaded is not None
    assert len(loaded.objects) == object_count
    assert digest_scene_geometry(loaded) == expected_digest
    benchmark.extra_info["digest"] = expected_digest


@pytest.mark.parametrize("object_count,mesh_cuts", [pytest.param(100, 1, id="easy-100-objs"), pytest.param(5000, 8, id="hard-5000-objs")])
def test_bench_blend_warm_reload(benchmark: BenchmarkFixture, scene: bpy.types.Scene, tmp_path: Path, object_count: int, mesh_cuts: int) -> None:
    """Measures warm OS-cache .blend reloads from an empty scene in every measured round."""
    build_instanced_field(scene, object_count=object_count, mesh_cuts=mesh_cuts)
    expected_digest = digest_scene_geometry(scene)
    blend_path = tmp_path / "bench.blend"
    assert bpy.ops.wm.save_as_mainfile(filepath=str(blend_path)) == {"FINISHED"}

    def setup() -> None:
        assert bpy.ops.wm.read_homefile(use_empty=True, use_factory_startup=True) == {"FINISHED"}

    assert benchmark.pedantic(bpy.ops.wm.open_mainfile, kwargs={"filepath": str(blend_path)}, setup=setup, rounds=3, warmup_rounds=1, iterations=1) == {"FINISHED"}
    loaded = bpy.context.scene
    assert loaded is not None
    assert len(loaded.objects) == object_count
    assert digest_scene_geometry(loaded) == expected_digest
    benchmark.extra_info["digest"] = expected_digest
