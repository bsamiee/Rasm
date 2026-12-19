"""Memfile push, undo, redo, and native `.blend` I/O with the extension's handlers installed."""

from collections.abc import Callable
from functools import partial
from pathlib import Path

import bpy
from mathutils import Matrix
import pytest

from rasm.blender_host.bench.scenes import build_instanced_field, digest_scene_geometry
from rasm.blender_host.telemetry import datablock_counts
from rasm.testing.bench import BenchmarkFixture, written

# --- [CONSTANTS] ------------------------------------------------------------------------

_ROUNDS = 10

# --- [OPERATIONS] -----------------------------------------------------------------------


def _moved(names: tuple[str, ...], _: str, /) -> None:
    bpy.data.objects[names[-1]].location.x += 0.5


def _lifted(_: tuple[str, ...], mesh: str, /) -> None:
    target = bpy.data.meshes[mesh]
    target.transform(Matrix.Translation((0.0, 0.0, 0.125)))
    target.update()


def _annotated(names: tuple[str, ...], _: str, /) -> None:
    bpy.data.objects[names[0]]["bench_payload"]["k00000"] = 10.0


def _edited(names: tuple[str, ...], mesh: str, /) -> None:
    _moved(names, mesh)
    _lifted(names, mesh)
    _annotated(names, mesh)


def _geometry() -> str:
    """Digests the context scene, read again as undo and loads replace it."""
    scene = bpy.context.scene
    assert scene is not None
    return digest_scene_geometry(scene)


# --- [COMPOSITION] ----------------------------------------------------------------------


def _field(scene: bpy.types.Scene, objects: int, cuts: int, idprops: int, /) -> tuple[tuple[str, ...], str]:
    built = build_instanced_field(scene, object_count=objects, mesh_cuts=cuts, idprop_count=idprops)
    mesh = built[0].data
    assert isinstance(mesh, bpy.types.Mesh)
    return tuple(obj.name for obj in built), mesh.name


@pytest.fixture(params=[pytest.param((100, 1, 500), id="scene=compact"), pytest.param((5000, 91, 100_000), id="scene=large")])
def field(request: pytest.FixtureRequest, scene: bpy.types.Scene) -> tuple[tuple[str, ...], str]:
    """Returns persistent names because Blender replaces object and mesh wrappers on load and undo."""
    objects, cuts, idprops = request.param
    return _field(scene, objects, cuts, idprops)


@pytest.fixture(
    params=[pytest.param(_moved, id="edit=transform"), pytest.param(_lifted, id="edit=shared-mesh"), pytest.param(_annotated, id="edit=id-property"), pytest.param(_edited, id="edit=mixed")]
)
def edit(request: pytest.FixtureRequest, scene: bpy.types.Scene) -> tuple[Callable[[], None], str]:
    """Selects one edit on the same scene, geometry, and nested IDProperties."""
    apply: Callable[[tuple[str, ...], str], None] = request.param
    names, mesh = _field(scene, 5000, 91, 100_000)
    return partial(apply, names, mesh), names[0]


# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_undo_pushed(benchmark: BenchmarkFixture, request: pytest.FixtureRequest, edit: tuple[Callable[[], None], str]) -> None:
    """Measures the memfile push of one edit's undo step, the edit made in setup and undone in teardown."""
    apply, root = edit
    digest, before = _geometry(), datablock_counts()
    assert bpy.ops.ed.undo_push(message="Initial") == {"FINISHED"}

    def restored() -> None:
        assert bpy.ops.ed.undo() == {"FINISHED"}

    assert benchmark.pedantic(partial(bpy.ops.ed.undo_push, message="Edit"), setup=apply, teardown=restored, rounds=_ROUNDS, warmup_rounds=1) == {"FINISHED"}
    match request.config.getoption("benchmark_disable"):
        case True:
            restored()
        case _:
            pass
    assert _geometry() == digest
    assert bpy.data.objects[root]["bench_payload"]["k00000"] == 0.0
    assert datablock_counts() == before
    benchmark.extra_info["digest"] = digest


def test_undo_stepped(benchmark: BenchmarkFixture, edit: tuple[Callable[[], None], str]) -> None:
    """Measures one memfile undo step back over an edit, the edit made and pushed in setup."""
    apply, root = edit
    digest, before = _geometry(), datablock_counts()
    assert bpy.ops.ed.undo_push(message="Initial") == {"FINISHED"}

    def pushed() -> None:
        apply()
        assert bpy.ops.ed.undo_push(message="Edit") == {"FINISHED"}

    assert benchmark.pedantic(bpy.ops.ed.undo, setup=pushed, rounds=_ROUNDS, warmup_rounds=1) == {"FINISHED"}
    assert _geometry() == digest
    assert bpy.data.objects[root]["bench_payload"]["k00000"] == 0.0
    assert datablock_counts() == before
    benchmark.extra_info["digest"] = digest


def test_redo_stepped(benchmark: BenchmarkFixture, edit: tuple[Callable[[], None], str]) -> None:
    """Measures restoring the same saved edit from the redo stack."""
    apply, root = edit
    assert bpy.ops.ed.undo_push(message="Initial") == {"FINISHED"}
    apply()
    assert bpy.ops.ed.undo_push(message="Edit") == {"FINISHED"}
    digest, before = _geometry(), datablock_counts()
    payload = bpy.data.objects[root]["bench_payload"]["k00000"]

    def undone() -> None:
        assert bpy.ops.ed.undo() == {"FINISHED"}

    assert benchmark.pedantic(bpy.ops.ed.redo, setup=undone, rounds=_ROUNDS, warmup_rounds=1) == {"FINISHED"}
    assert (_geometry(), bpy.data.objects[root]["bench_payload"]["k00000"], datablock_counts()) == (digest, payload, before)
    benchmark.extra_info["digest"] = digest


def test_blend_saved(benchmark: BenchmarkFixture, field: tuple[tuple[str, ...], str], tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """Measures a copy save of the open file, its load checked outside the rounds."""
    path, digest, before = tmp_path / "bench.blend", _geometry(), datablock_counts()
    preferences = bpy.context.preferences
    assert preferences is not None
    monkeypatch.setattr(preferences.filepaths, "save_version", 0)
    save = partial(bpy.ops.wm.save_as_mainfile, filepath=str(path), copy=True)

    assert benchmark(save) == {"FINISHED"}
    assert datablock_counts() == before
    metrics = written(save, calls=1)
    assert bpy.ops.wm.open_mainfile(filepath=str(path)) == {"FINISHED"}
    assert (_geometry(), len(bpy.data.objects)) == (digest, len(field[0]))
    benchmark.extra_info |= {"digest": digest, **metrics}


def test_blend_loaded_warm(benchmark: BenchmarkFixture, field: tuple[tuple[str, ...], str], tmp_path: Path) -> None:
    """Measures a cached file load into a fresh empty scene."""
    path, digest = tmp_path / "bench.blend", _geometry()
    assert bpy.ops.wm.save_as_mainfile(filepath=str(path)) == {"FINISHED"}

    def emptied() -> None:
        assert bpy.ops.wm.read_homefile(use_empty=True, use_factory_startup=True) == {"FINISHED"}

    load = partial(bpy.ops.wm.open_mainfile, filepath=str(path))
    assert load() == {"FINISHED"}
    assert benchmark.pedantic(load, setup=emptied, rounds=_ROUNDS) == {"FINISHED"}
    assert (_geometry(), len(bpy.data.objects)) == (digest, len(field[0]))
    benchmark.extra_info["digest"] = digest
