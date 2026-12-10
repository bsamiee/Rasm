"""Benchmarks for Blender 5.4 memfile undo/redo stress (`bpy.app.memory_usage_undo`) and warm `.blend` save/reload I/O."""

from pathlib import Path

import bpy
import pytest
from rasm_bench_blender_support import BenchmarkFixture, build_instanced_field, digest_scene_geometry

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("object_count,mesh_cuts,idprop_count", [pytest.param(50, 1, 500, id="easy-50-objs-500-idprops"), pytest.param(800, 4, 25_000, id="hard-800-objs-25k-idprops")])
def test_bench_memfile_undo_redo_cycles(benchmark: BenchmarkFixture, scene: bpy.types.Scene, object_count: int, mesh_cuts: int, idprop_count: int) -> None:
    """Measures 5 consecutive memfile `undo_push`/`undo`/`redo` cycles with heavy meshes and IDProperty payloads."""
    objects = build_instanced_field(scene, object_count=object_count, mesh_cuts=mesh_cuts, idprop_count=idprop_count)
    assert bpy.ops.ed.undo_push(message="Initial bench state") == {"FINISHED"}
    expected_digest = digest_scene_geometry(scene)

    def run() -> tuple[int, str]:
        for step in range(5):
            obj = bpy.data.objects[objects[step % len(objects)].name]
            obj.location.x += 0.5
            assert bpy.ops.ed.undo_push(message=f"Step {step}") == {"FINISHED"}
        for _ in range(5):
            assert bpy.ops.ed.undo() == {"FINISHED"}
        for _ in range(5):
            assert bpy.ops.ed.redo() == {"FINISHED"}
        for _ in range(5):
            assert bpy.ops.ed.undo() == {"FINISHED"}
        current = bpy.context.scene
        assert current is not None
        return int(bpy.app.memory_usage_undo()), digest_scene_geometry(current)

    undo_bytes, restored_digest = benchmark(run)
    assert undo_bytes > 0
    assert restored_digest == expected_digest


@pytest.mark.parametrize("object_count,mesh_cuts", [pytest.param(50, 1, id="easy-50-objs"), pytest.param(800, 4, id="hard-800-objs")])
def test_bench_blend_save_and_warm_reload(benchmark: BenchmarkFixture, scene: bpy.types.Scene, tmp_path: Path, object_count: int, mesh_cuts: int) -> None:
    """Measures `.blend` write and warm OS-cache `wm.open_mainfile` reload across small and complex instanced scenes."""
    build_instanced_field(scene, object_count=object_count, mesh_cuts=mesh_cuts)
    expected_digest = digest_scene_geometry(scene)
    blend_path = tmp_path / f"bench_{object_count}.blend"
    assert bpy.ops.wm.save_as_mainfile(filepath=str(blend_path)) == {"FINISHED"}
    assert bpy.ops.wm.read_homefile(use_empty=True, use_factory_startup=True) == {"FINISHED"}

    def run() -> tuple[int, str]:
        assert bpy.ops.wm.open_mainfile(filepath=str(blend_path)) == {"FINISHED"}
        loaded = bpy.context.scene
        assert loaded is not None
        return len(loaded.objects), digest_scene_geometry(loaded)

    loaded_count, loaded_digest = benchmark(run)
    assert loaded_count == object_count
    assert loaded_digest == expected_digest
