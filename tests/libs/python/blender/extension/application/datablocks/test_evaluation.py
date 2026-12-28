"""ID lifetime and mesh evaluation through native scene updates."""

from collections.abc import Callable
from pathlib import Path

import bpy
from expression import NOTHING, Ok, Some
from mathutils import Vector
import pytest

from rasm.addons.lifecycle.callbacks import Handler
from rasm.blender_host.addons import Registered
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.evaluation.depsgraph import ObjectInstances
from rasm.datablocks.evaluation.geometry import evaluated_mesh, surface_hit
from rasm.datablocks.evaluation.updates import UpdateKind, when_updated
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
    """`IdReference` resolves across `ed.undo()` and unrelated deletions, reaches an embedded `NodeTree` through the material that holds it, and expires with that material."""
    mat = bpy.data.materials.new("ProbeMat")
    assert mat.node_tree is not None
    tree_reference = IdReference.of(mat.node_tree)
    cube_reference = IdReference.of(cube)

    assert embedding_id(mat.node_tree) == Some(mat)
    assert settled(tree_reference.resolve()) == mat.node_tree

    assert bpy.ops.ed.undo_push(message="Before move") == {"FINISHED"}
    cube.location.x = 7.0
    assert bpy.ops.ed.undo_push(message="Moved") == {"FINISHED"}
    assert bpy.ops.ed.undo() == {"FINISHED"}

    resolved_cube = settled(cube_reference.resolve())
    assert resolved_cube.location.x == pytest.approx(0.0)
    resolved_tree = settled(tree_reference.resolve())
    assert resolved_tree.id_data == bpy.data.materials["ProbeMat"].node_tree

    tracked = (IdReference[bpy.types.ID].of(resolved_cube), IdReference[bpy.types.ID].of(resolved_tree))
    bpy.data.batch_remove(ids=(bpy.data.materials["ProbeMat"],))
    assert IdReference.live(tracked) == {cube_reference: resolved_cube}
    refused(tree_reference.resolve(), Reason.ABSENT)


def test_idname_distinguishes_local_and_linked_blocks(detached_library: Callable[[], Path]) -> None:
    """`IdName.resolve` separates local `(name, None)` from linked `(name, filepath)` and refuses a wrong kind or a missing name."""
    local = bpy.data.worlds.new("SharedName")
    local_id = IdName.of(local)
    refused(local_id.resolve(bpy.types.Mesh), Reason.ABSENT)

    local.use_fake_user = True
    library = detached_library()
    fresh_local = bpy.data.worlds.new(local_id.name)
    assert bpy.ops.wm.link(directory=f"{library}/World/", filename=local_id.name) == {"FINISHED"}
    linked = bpy.data.worlds[local_id.name, str(library)]

    assert settled(local_id.resolve(bpy.types.World)) == fresh_local
    assert settled(IdName.of(linked).resolve(bpy.types.World)) == linked
    assert local_id != IdName.of(linked)


def test_a_linked_reference_names_the_same_block_after_its_library_loads_again(detached_library: Callable[[], Path]) -> None:
    """Blender gives a linked data-block a new `session_uid` at each load of its library, and frees the old one."""
    bpy.data.worlds.new("Dusk").use_fake_user = True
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
    assert IdReference.live((reference,)) == {reference: current}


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
    drawn, target = ObjectInstances.of(depsgraph), IdReference.of(cube)

    origin, down = Vector((0.25, -0.5, 5.0)), Vector((0.0, 0.0, -1.0))
    native_hit, point, normal, face = cube.ray_cast(origin, down, distance=10.0, depsgraph=depsgraph)
    assert native_hit
    assert settled(surface_hit(cube, depsgraph, origin, 10.0, down)) == Some((point, normal, face))
    assert settled(surface_hit(cube, depsgraph, origin, 0.5, down)) == NOTHING
    nearest, _, _ = settled(surface_hit(cube, depsgraph, Vector((4.0, -0.25, 0.5)), 10.0)).value
    assert nearest.to_tuple() == pytest.approx((1.0, -0.25, 0.5))

    seen: list[UpdateKind] = []

    def capture(_scene: bpy.types.Scene, updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Ok[None]:
        seen.extend(UpdateKind.of(item) for item in updates if item.id is not None and IdReference.of(item.id) == target)
        return Ok(None)

    registered((Handler(bpy.app.handlers.depsgraph_update_post, when_updated((bpy.types.Object,), capture)),))
    cube.location.z = 9.0
    depsgraph.update()

    (matrix,) = drawn.matrix_world[drawn.object_indices == drawn.objects.index(target)]
    assert matrix[:3, 3].tolist() == pytest.approx(location)
    assert any(UpdateKind.TRANSFORM in kinds for kinds in seen)
