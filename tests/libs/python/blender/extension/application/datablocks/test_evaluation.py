"""ID lifetime and mesh evaluation through native scene updates."""

from collections.abc import Callable
from pathlib import Path

import bpy
from expression import NOTHING, Ok, Some
from mathutils import Vector
import numpy
import pytest

from rasm.addons.lifecycle.callbacks import Handler
from rasm.blender_host.addons import Registered
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.evaluation.depsgraph import ObjectInstances
from rasm.datablocks.evaluation.geometry import Geometry
from rasm.datablocks.evaluation.meshes import evaluated_mesh, surface_hit
from rasm.datablocks.evaluation.updates import IdUpdate, UpdateKind
from rasm.datablocks.ids.references import embedding_id, IdName, IdReference
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def cube(scene: bpy.types.Scene) -> bpy.types.Object:
    """Create a mesh in the scene used by the dependency graph."""
    bpy.ops.mesh.primitive_cube_add()
    obj = bpy.context.object
    assert obj is not None
    assert obj.name in scene.objects
    return obj


# --- [TESTS] ----------------------------------------------------------------------------


def test_id_reference_survives_undo_and_expires_on_embedded_tree_removal(cube: bpy.types.Object) -> None:
    """`IdReference` resolves across an undo and unrelated deletions, reaches an embedded tree through the material that holds it, and expires with that material."""
    mat = bpy.data.materials.new("ProbeMat")
    assert mat.node_tree is not None
    tree_handle = IdReference.of(mat.node_tree)
    cube_handle = IdReference.of(cube)

    assert embedding_id(mat.node_tree) == Some(mat)
    assert settled(tree_handle.resolve()) == mat.node_tree

    assert bpy.ops.ed.undo_push(message="Before move") == {"FINISHED"}
    cube.location.x = 7.0
    assert bpy.ops.ed.undo_push(message="Moved") == {"FINISHED"}
    assert bpy.ops.ed.undo() == {"FINISHED"}

    resolved_cube = settled(cube_handle.resolve())
    assert resolved_cube.location.x == pytest.approx(0.0)
    resolved_tree = settled(tree_handle.resolve())
    assert resolved_tree.id_data == bpy.data.materials["ProbeMat"].node_tree

    tracked = {IdReference[bpy.types.ID].of(resolved_cube): "cube", IdReference[bpy.types.ID].of(resolved_tree): "tree"}
    bpy.data.batch_remove(ids=(bpy.data.materials["ProbeMat"],))
    assert IdReference.live(tracked) == {cube_handle: resolved_cube}
    refused(tree_handle.resolve(), Reason.ABSENT)


def test_idname_distinguishes_local_and_linked_blocks(detached_library: Callable[[], Path]) -> None:
    """`IdName.resolve` separates local `(name, None)` from linked `(name, filepath)` and returns `NOTHING` on wrong kind or missing name."""
    local = bpy.data.worlds.new("SharedName")
    local_id = IdName.of(local)
    assert local_id.resolve(bpy.types.Mesh) == NOTHING

    local.use_fake_user = True
    library = detached_library()
    fresh_local = bpy.data.worlds.new(local_id.name)
    assert bpy.ops.wm.link(directory=f"{library}/World/", filename=local_id.name) == {"FINISHED"}
    linked = bpy.data.worlds[local_id.name, str(library)]

    assert local_id.resolve(bpy.types.World) == Some(fresh_local)
    assert IdName.of(linked).resolve(bpy.types.World) == Some(linked)
    assert local_id != IdName.of(linked)


def test_a_linked_reference_names_the_same_block_after_its_library_loads_again(detached_library: Callable[[], Path]) -> None:
    """Blender gives a linked data-block a new `session_uid` at each load of its library, and frees the old one."""
    world = bpy.data.worlds.new("Dusk")
    world.use_fake_user = True
    path = detached_library()
    assert bpy.ops.wm.link(directory=f"{path}/World/", filename="Dusk") == {"FINISHED"}
    linked = bpy.data.worlds["Dusk", str(path)]
    linked.use_fake_user = True
    reference, before = IdReference.of(linked), linked.session_uid
    assert linked.library is not None

    linked.library.reload()

    current = bpy.data.worlds["Dusk", str(path)]
    assert current.session_uid != before
    assert settled(reference.resolve()) == current
    assert IdReference.live((reference,)) == {IdReference.of(current): current}


def test_evaluated_mesh_is_cleared_when_caller_raises(scene: bpy.types.Scene, cube: bpy.types.Object) -> None:
    """A failed consumer must release the temporary mesh."""
    depsgraph = bpy.context.evaluated_depsgraph_get()
    captured: list[bpy.types.Mesh] = []

    def interrupt() -> None:
        with evaluated_mesh(cube, depsgraph) as held:
            captured.append(settled(held))
            assert len(captured[0].vertices) == 8
            raise RuntimeError("interrupted mesh consumer")

    with pytest.raises(RuntimeError, match="interrupted mesh consumer"):
        interrupt()

    with pytest.raises(ReferenceError):
        _ = len(captured[0].vertices)

    empty = bpy.data.objects.new("Empty", None)
    scene.collection.objects.link(empty)
    with evaluated_mesh(empty, depsgraph) as held:
        refused(held, BlenderReason.REFUSED)


def test_surface_queries_answer_as_blender_does_and_updates_outlast_their_handler(registered: Registered, cube: bpy.types.Object) -> None:
    """Hits match `ray_cast`, a miss is Nothing, and a transform update keeps its object and kind after the handler returns."""
    depsgraph = bpy.context.evaluated_depsgraph_get()
    origin, down = Vector((0.25, -0.5, 5.0)), Vector((0.0, 0.0, -1.0))
    ray = settled(surface_hit(cube, depsgraph, origin, 10.0, down)).value
    native_hit, point, normal, face = cube.ray_cast(origin, down, distance=10.0, depsgraph=depsgraph)
    assert native_hit
    assert (ray.location, ray.normal, ray.face) == (point.to_tuple(), normal.to_tuple(), face)
    assert settled(surface_hit(cube, depsgraph, origin, 0.5, down)) == NOTHING
    nearest = settled(surface_hit(cube, depsgraph, Vector((4.0, -0.25, 0.5)), 10.0)).value
    assert nearest.location == pytest.approx((1.0, -0.25, 0.5))

    seen_updates: list[IdUpdate] = []
    target = IdReference.of(cube)

    def capture(_scene: bpy.types.Scene, graph: bpy.types.Depsgraph) -> Ok[None]:
        seen_updates.extend(entry for item in graph.updates for entry in IdUpdate.of(item).to_list() if entry.reference == target)
        return Ok(None)

    registered((Handler(bpy.app.handlers.depsgraph_update_post, capture),))
    cube.location.z = 9.0
    depsgraph.update()
    assert any(UpdateKind.TRANSFORM in entry.changes for entry in seen_updates)


def test_a_crowd_reads_as_arrays_that_outlast_the_graph(scene: bpy.types.Scene, cube: bpy.types.Object) -> None:
    """Every instance has the matrix and identity Blender gives it while iterating, and the instancer's own geometry places the same copies."""
    ground = bpy.data.meshes.new("Ground")
    ground.from_pydata(((0.0, 0.0, 0.0), (3.0, 0.0, 0.0), (3.0, 2.0, 0.0), (0.0, 2.0, 1.0)), (), ((0, 1, 2, 3),))
    crowd = bpy.data.objects.new("Crowd", ground)
    crowd.location = (0.0, 5.0, 0.0)
    crowd.rotation_euler.z = 0.5
    scene.collection.objects.link(crowd)
    cube.parent = crowd
    cube.location = (0.0, 0.0, 0.25)
    crowd.instance_type = "VERTS"
    depsgraph = bpy.context.evaluated_depsgraph_get()

    drawn = ObjectInstances.of(depsgraph)
    native = [([list(row.to_tuple()) for row in item.matrix_world], list(item.persistent_id), item.is_instance) for item in depsgraph.object_instances]
    geometry = settled(Geometry.of(crowd, depsgraph))
    crowd.instance_type = "NONE"
    depsgraph.update()

    assert [(matrix, row, index >= 0) for matrix, row, index in zip(drawn.matrix_world.tolist(), drawn.persistent_id.tolist(), drawn.instancer_indices, strict=True)] == native
    placed = drawn.matrix_world[drawn.instancer_indices >= 0]
    assert len(placed) == 4
    assert {drawn.instancers[index] for index in drawn.instancer_indices if index >= 0} == {(IdReference.of(crowd), None)}
    (root, world), (copied, transforms) = geometry.realized()
    assert root is geometry
    assert world.shape == (1, 4, 4)
    assert copied == IdReference.of(cube)
    numpy.testing.assert_allclose(transforms, placed, atol=1e-5)
