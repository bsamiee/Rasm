"""ID lifetime and mesh evaluation through native scene updates."""

from collections.abc import Callable
from pathlib import Path

import bpy
from expression import NOTHING, Ok, Some
from mathutils import Vector
import pytest

from rasm.addons.lifecycle.callbacks import DepsgraphHandler
from rasm.blender_host.plugin import Registered
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.evaluation.depsgraph import instances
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
    """`IdReference` resolves across `ed.undo()` and unrelated deletions, tracks embedded `NodeTree` via its holder's `session_uid`, and expires after removal."""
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
    assert IdReference.live(tracked, bpy.data.all_ids) == {cube_handle: resolved_cube}
    assert tracked == {cube_handle: "cube"}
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


def test_instance_geometry_and_update_are_observed_at_native_boundaries(registered: Registered, cube: bpy.types.Object) -> None:
    """Compare geometry queries with Blender and observe a later transform update."""
    location = (3.0, -2.0, 5.0)
    cube.location = location
    depsgraph = bpy.context.evaluated_depsgraph_get()
    (instance,) = (item for item in instances(depsgraph) if item.source == cube)

    origin, down = Vector((0.25, -0.5, 5.0)), Vector((0.0, 0.0, -1.0))
    ray = settled(surface_hit(cube, depsgraph, origin, 10.0, Some(down))).value
    native_hit, point, normal, face = cube.ray_cast(origin, down, distance=10.0, depsgraph=depsgraph)
    assert native_hit
    assert (ray.location, ray.normal, ray.face) == (point.to_tuple(), normal.to_tuple(), face)
    assert settled(surface_hit(cube, depsgraph, origin, 0.5, Some(down))) == NOTHING
    nearest = settled(surface_hit(cube, depsgraph, Vector((4.0, -0.25, 0.5)), 10.0)).value
    assert nearest.location == pytest.approx((1.0, -0.25, 0.5))

    seen_updates: list[IdUpdate] = []
    target = IdReference.of(cube)

    def capture(_scene: bpy.types.Scene, graph: bpy.types.Depsgraph) -> Ok[None]:
        seen_updates.extend(entry for item in graph.updates for entry in IdUpdate.of(item).to_list() if entry.reference == target)
        return Ok(None)

    registered((DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=capture),))
    cube.location.z = 9.0
    depsgraph.update()

    assert tuple(row[3] for row in instance.matrix[:3]) == pytest.approx(location)
    assert any(UpdateKind.TRANSFORM in entry.changes for entry in seen_updates)
