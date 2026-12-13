"""Memfile undo and `.blend` save and load with the extension's handlers held: one edit's undo push, one undo step, a copy save, and a load into an empty session."""

from functools import partial
from pathlib import Path

import bpy
from mathutils import Matrix
import pytest

from rasm.blender_host.bench.scenes import build_instanced_field, digest_scene_geometry
from rasm.blender_host.plugin import datablock_counts
from rasm.testing.bench import BenchmarkFixture, written

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

_ROUNDS = 30
_LIFT = Matrix.Translation((0.0, 0.0, 0.125))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _edited(names: tuple[str, ...], mesh: str, /) -> None:
    """Moves the last object, lifts the shared mesh, and writes one IDProperty, each resolved by name as undo reloads them."""
    bpy.data.objects[names[-1]].location.x += 0.5
    bpy.data.meshes[mesh].transform(_LIFT)
    bpy.data.meshes[mesh].update()
    bpy.data.objects[names[0]]["bench_payload"]["k00000"] = 10.0


def _geometry() -> str:
    """Digests the context scene, read again as undo and loads replace it."""
    scene = bpy.context.scene
    assert scene is not None
    return digest_scene_geometry(scene)


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(params=[pytest.param((100, 1, 500), id="objects=100"), pytest.param((5000, 91, 100_000), id="objects=5000")])
def field(request: pytest.FixtureRequest, scene: bpy.types.Scene) -> tuple[tuple[str, ...], str]:
    """Builds the instanced field of a case over one shared mesh and one IDProperty payload, returning object names and the mesh name, the keys undo keeps."""
    objects, cuts, idprops = request.param
    built = build_instanced_field(scene, object_count=objects, mesh_cuts=cuts, idprop_count=idprops)
    assert isinstance(mesh := built[0].data, bpy.types.Mesh)
    return tuple(obj.name for obj in built), mesh.name


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


def test_undo_pushed(benchmark: BenchmarkFixture, field: tuple[tuple[str, ...], str]) -> None:
    """Measures the memfile push of one edit's undo step, the edit made in setup and undone in teardown."""
    digest, before = _geometry(), datablock_counts()
    assert bpy.ops.ed.undo_push(message="Initial") == {"FINISHED"}

    assert benchmark.pedantic(partial(bpy.ops.ed.undo_push, message="Edit"), setup=partial(_edited, *field), teardown=bpy.ops.ed.undo, rounds=_ROUNDS, warmup_rounds=1) == {"FINISHED"}
    assert _geometry() == digest
    assert bpy.data.objects[field[0][0]]["bench_payload"]["k00000"] == 0.0
    assert datablock_counts() == before
    benchmark.extra_info["digest"] = digest


def test_undo_stepped(benchmark: BenchmarkFixture, field: tuple[tuple[str, ...], str]) -> None:
    """Measures one memfile undo step back over an edit, the edit made and pushed in setup."""
    digest, before = _geometry(), datablock_counts()
    assert bpy.ops.ed.undo_push(message="Initial") == {"FINISHED"}

    def pushed() -> None:
        _edited(*field)
        assert bpy.ops.ed.undo_push(message="Edit") == {"FINISHED"}

    assert benchmark.pedantic(bpy.ops.ed.undo, setup=pushed, rounds=_ROUNDS, warmup_rounds=1) == {"FINISHED"}
    assert _geometry() == digest
    assert bpy.data.objects[field[0][0]]["bench_payload"]["k00000"] == 0.0
    assert datablock_counts() == before
    benchmark.extra_info["digest"] = digest


def test_blend_saved(benchmark: BenchmarkFixture, field: tuple[tuple[str, ...], str], tmp_path: Path) -> None:
    """Measures a copy save of the open file, its load checked outside the rounds."""
    path, digest, before = tmp_path / "bench.blend", _geometry(), datablock_counts()
    save = partial(bpy.ops.wm.save_as_mainfile, filepath=str(path), copy=True)

    assert benchmark(save) == {"FINISHED"}
    assert datablock_counts() == before
    metrics = written(save, calls=1)
    assert bpy.ops.wm.open_mainfile(filepath=str(path)) == {"FINISHED"}
    assert (_geometry(), len(bpy.data.objects)) == (digest, len(field[0]))
    benchmark.extra_info |= {"digest": digest, **metrics}


def test_blend_loaded(benchmark: BenchmarkFixture, field: tuple[tuple[str, ...], str], tmp_path: Path) -> None:
    """Measures the load of a saved file into an empty session, the empty factory file read in setup."""
    path, digest = tmp_path / "bench.blend", _geometry()
    assert bpy.ops.wm.save_as_mainfile(filepath=str(path)) == {"FINISHED"}

    def emptied() -> None:
        assert bpy.ops.wm.read_homefile(use_empty=True, use_factory_startup=True) == {"FINISHED"}

    assert benchmark.pedantic(partial(bpy.ops.wm.open_mainfile, filepath=str(path)), setup=emptied, rounds=_ROUNDS, warmup_rounds=1) == {"FINISHED"}
    assert (_geometry(), len(bpy.data.objects)) == (digest, len(field[0]))
    benchmark.extra_info["digest"] = digest
