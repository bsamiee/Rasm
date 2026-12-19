"""Memfile edits and native blend-file I/O with the extension handlers installed."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial
from pathlib import Path

import bpy
from mathutils import Matrix
import pytest

from rasm.blender_host.bench.scenes import build_instanced_field, digest_scene_geometry
from rasm.testing.bench import BenchmarkFixture, written


@pytest.fixture
def blend(scene: bpy.types.Scene, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, field: tuple[int, int, int]) -> Path:
    """Populate the scene and provide its temporary copy-save destination."""
    objects, cuts, properties = field
    build_instanced_field(scene, object_count=objects, mesh_cuts=cuts, idprop_count=properties)
    preferences = bpy.context.preferences
    assert preferences is not None
    monkeypatch.setattr(preferences.filepaths, "save_version", 0)
    return tmp_path / "field.blend"


def _geometry() -> str:
    scene = bpy.context.scene
    assert scene is not None
    return digest_scene_geometry(scene)


@pytest.mark.parametrize("field", [pytest.param((100, 1, 500), id="scene=compact"), pytest.param((5000, 91, 100_000), id="scene=large")])
@pytest.mark.parametrize("save", [pytest.param(True, id="operation=save"), pytest.param(False, id="operation=load-warm")])
def test_blend_io(benchmark: BenchmarkFixture, blend: Path, *, save: bool) -> None:
    """Measure copy-save or load with a warm file cache and fresh native scene state."""
    digest = _geometry()
    write = partial(bpy.ops.wm.save_as_mainfile, filepath=str(blend), copy=True)
    load = partial(bpy.ops.wm.open_mainfile, filepath=str(blend))

    def emptied() -> None:
        assert bpy.ops.wm.read_homefile(use_empty=True, use_factory_startup=True) == {"FINISHED"}

    match save:
        case True:
            assert benchmark(write) == {"FINISHED"}
            benchmark.extra_info.update(written(write, calls=1))
            assert load() == {"FINISHED"}
        case False:
            assert write() == {"FINISHED"}
            assert load() == {"FINISHED"}
            assert benchmark.pedantic(load, setup=emptied, rounds=10) == {"FINISHED"}
    assert _geometry() == digest
    benchmark.extra_info.update(digest=digest, blend_bytes=blend.stat().st_size)


@pytest.mark.parametrize(
    "parts", [pytest.param((0,), id="edit=transform"), pytest.param((1,), id="edit=shared-mesh"), pytest.param((2,), id="edit=id-property"), pytest.param((0, 1, 2), id="edit=mixed")]
)
@pytest.mark.parametrize("step", ["push", "undo", "redo"])
def test_memfile_step(benchmark: BenchmarkFixture, scene: bpy.types.Scene, parts: tuple[int, ...], step: str) -> None:
    """Measure each native memfile operation independently over one untimed scene edit."""
    root, *_, last = build_instanced_field(scene, object_count=5000, mesh_cuts=91, idprop_count=100_000)
    mesh = root.data
    assert isinstance(mesh, bpy.types.Mesh)
    first_name, last_name, mesh_name = root.name, last.name, mesh.name
    translation = Matrix.Translation((0.0, 0.0, 0.125))

    def move() -> None:
        bpy.data.objects[last_name].location.x += 0.5

    def lift() -> None:
        target = bpy.data.meshes[mesh_name]
        target.transform(translation)
        target.update()

    def annotate() -> None:
        bpy.data.objects[first_name]["bench_payload"]["k00000"] = 10.0

    operations: tuple[Callable[[], None], ...] = (move, lift, annotate)
    selected = tuple(operations[part] for part in parts)

    def edit() -> None:
        for operation in selected:
            operation()

    push = partial(bpy.ops.ed.undo_push, message="Edit")
    undo, redo = bpy.ops.ed.undo, bpy.ops.ed.redo

    def prepare_undo() -> None:
        edit()
        assert push() == {"FINISHED"}

    def restore() -> None:
        assert undo() == {"FINISHED"}

    original = _geometry()
    assert bpy.ops.ed.undo_push(message="Initial") == {"FINISHED"}
    match step:
        case "push":
            with ExitStack() as round_state:

                def prepared() -> None:
                    edit()
                    round_state.callback(restore)

                assert benchmark.pedantic(push, setup=prepared, teardown=round_state.close, rounds=10, warmup_rounds=1) == {"FINISHED"}
        case "undo":
            assert benchmark.pedantic(undo, setup=prepare_undo, rounds=10, warmup_rounds=1) == {"FINISHED"}
        case _:
            prepare_undo()
            assert benchmark.pedantic(redo, setup=restore, rounds=10, warmup_rounds=1) == {"FINISHED"}
    digest = _geometry()
    payload = bpy.data.objects[first_name]["bench_payload"]["k00000"]
    assert step == "redo" or (digest, payload) == (original, 0.0)
    benchmark.extra_info.update(digest=digest, id_property=payload)
