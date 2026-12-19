"""Host identity across undo, evaluated geometry, and Blender image access."""

from pathlib import Path

import bpy
from expression import NOTHING, Ok, Some
from mathutils import Matrix, Vector
import numpy
import pytest

from rasm.blender.data.ids.evaluation import hit, instances, meshed, Update
from rasm.blender.data.ids.images import aspect, ImageTag, load_imbuf, pixels, read_pixels_into, Tag
from rasm.blender.data.ids.references import Handle, holder, IdName, retained
from rasm.blender.data.lifecycle.events import Change
from rasm.blender.data.lifecycle.registration import DepsgraphHandler
from rasm.blender.data.rna.descriptors import written
from rasm.blender.errors import HostReason
from rasm.blender_host.bench.devices import configure_cycles_cpu
from rasm.blender_host.bench.scenes import digest_scene_geometry
from rasm.blender_host.plugin import Registered
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _cube_object(scene: bpy.types.Scene, name: str = "UnitCube") -> bpy.types.Object:
    mesh = bpy.data.meshes.new(name)
    verts = [(x, y, z) for x in (-1.0, 1.0) for y in (-1.0, 1.0) for z in (-1.0, 1.0)]
    faces = [(0, 1, 3, 2), (4, 6, 7, 5), (0, 4, 5, 1), (2, 3, 7, 6), (0, 2, 6, 4), (1, 5, 7, 3)]
    mesh.from_pydata(verts, [], faces)
    mesh.update()
    obj = bpy.data.objects.new(name, mesh)
    scene.collection.objects.link(obj)
    return obj


def test_scene_geometry_digest_tracks_mesh_binding(scene: bpy.types.Scene) -> None:
    """Replacing one instance's mesh with a geometrically identical copy changes the fingerprint."""
    cube = _cube_object(scene)
    mesh = cube.data
    assert isinstance(mesh, bpy.types.Mesh)
    instance = bpy.data.objects.new("Instance", mesh)
    scene.collection.objects.link(instance)
    shared = digest_scene_geometry(scene)

    instance.data = mesh.copy()
    assert digest_scene_geometry(scene) != shared

    instance.data = mesh
    assert digest_scene_geometry(scene) == shared


def test_scene_geometry_digest_tracks_parent_and_placement(scene: bpy.types.Scene) -> None:
    """Parenting and a parent-relative offset both register before dependency graph evaluation."""
    cube = _cube_object(scene)
    pivot = bpy.data.objects.new("Pivot", None)
    scene.collection.objects.link(pivot)
    unparented = digest_scene_geometry(scene)

    cube.parent = pivot
    parented = digest_scene_geometry(scene)
    assert parented != unparented

    cube.matrix_parent_inverse = Matrix.Translation((2**-22, 0.0, 0.0))
    assert digest_scene_geometry(scene) != parented


def test_scene_geometry_digest_tracks_loose_edges(scene: bpy.types.Scene) -> None:
    """Changing either ordered endpoint of a wire registers without faces."""
    mesh = bpy.data.meshes.new("Wire")
    mesh.from_pydata([(0, 0, 0), (2, 0, 0), (0, 4, 0)], [(0, 1)], [])
    scene.collection.objects.link(bpy.data.objects.new("Wire", mesh))
    original = digest_scene_geometry(scene)

    mesh.edges[0].vertices = (1, 0)
    assert digest_scene_geometry(scene) != original

    mesh.edges[0].vertices = (0, 2)
    assert digest_scene_geometry(scene) != original

    mesh.edges[0].vertices = (0, 1)
    assert digest_scene_geometry(scene) == original


def test_scene_geometry_digest_tracks_face_winding(scene: bpy.types.Scene) -> None:
    """Flipping face winding changes the scene geometry digest and flipping back restores it."""
    cube = _cube_object(scene)
    mesh = cube.data
    assert isinstance(mesh, bpy.types.Mesh)
    original = digest_scene_geometry(scene)

    mesh.polygons[0].flip()
    assert digest_scene_geometry(scene) != original

    mesh.polygons[0].flip()
    assert digest_scene_geometry(scene) == original


def test_scene_geometry_digest_tracks_object_visibility(scene: bpy.types.Scene) -> None:
    """Render and viewport visibility each change the digest while viewport selection lock does not."""
    cube = _cube_object(scene)
    visible = digest_scene_geometry(scene)

    cube.hide_render = True
    render_hidden = digest_scene_geometry(scene)
    cube.hide_render = False

    cube.hide_viewport = True
    viewport_hidden = digest_scene_geometry(scene)
    assert len({visible, render_hidden, viewport_hidden}) == 3

    cube.hide_viewport = False
    cube.hide_select = True
    assert digest_scene_geometry(scene) == visible


def test_handle_survives_undo_and_resolves_embedded_node_trees(scene: bpy.types.Scene) -> None:
    """`Handle` resolves across `ed.undo()` and unrelated deletions, tracks embedded `NodeTree` via its holder's `session_uid`, and expires after removal."""
    cube = _cube_object(scene)
    mat = bpy.data.materials.new("ProbeMat")
    assert mat.node_tree is not None
    tree_handle = Handle.of(mat.node_tree)
    cube_handle = Handle.of(cube)

    assert holder(mat.node_tree) == Some(mat)
    assert settled(tree_handle.resolve()) == mat.node_tree

    assert bpy.ops.ed.undo_push(message="Before move") == {"FINISHED"}
    cube.location.x = 7.0
    assert bpy.ops.ed.undo_push(message="Moved") == {"FINISHED"}
    assert bpy.ops.ed.undo() == {"FINISHED"}

    resolved_cube = settled(cube_handle.resolve())
    assert resolved_cube.location.x == pytest.approx(0.0)
    resolved_tree = settled(tree_handle.resolve())
    assert resolved_tree.id_data == bpy.data.materials["ProbeMat"].node_tree

    tracked = {Handle[bpy.types.ID].of(resolved_cube): "cube", Handle[bpy.types.ID].of(resolved_tree): "tree"}
    bpy.data.batch_remove(ids=(bpy.data.materials["ProbeMat"],))
    assert retained(tracked, bpy.data.all_ids) == {cube_handle: resolved_cube}
    assert tracked == {cube_handle: "cube"}
    refused(tree_handle.resolve(), Reason.ABSENT)


def test_idname_distinguishes_local_and_linked_blocks(tmp_path: Path) -> None:
    """`IdName.resolve` separates local `(name, None)` from linked `(name, filepath)` and returns `NOTHING` on wrong kind or missing name."""
    local = bpy.data.worlds.new("SharedName")
    local_id = IdName.of(local)
    assert local_id == IdName(name="SharedName")
    assert local_id.resolve(bpy.types.World) == Some(local)
    assert local_id.resolve(bpy.types.Mesh) == NOTHING
    assert IdName(name="Missing").resolve(bpy.types.World) == NOTHING

    blend = tmp_path / "idname_lib.blend"
    local.use_fake_user = True
    assert bpy.ops.wm.save_as_mainfile(filepath=str(blend)) == {"FINISHED"}

    bpy.ops.wm.read_homefile(use_empty=True, use_factory_startup=True)
    fresh_local = bpy.data.worlds.new("SharedName")
    assert bpy.ops.wm.link(directory=f"{blend}/World/", filename="SharedName") == {"FINISHED"}
    linked = bpy.data.worlds["SharedName", str(blend)]

    assert IdName.of(fresh_local).resolve(bpy.types.World) == Some(fresh_local)
    assert IdName.of(linked).resolve(bpy.types.World) == Some(linked)
    assert IdName.of(fresh_local) != IdName.of(linked)


def test_evaluation_meshed_clears_on_error_and_instances_hit_and_update_work(registered: Registered, scene: bpy.types.Scene) -> None:
    """`meshed` clears temporary meshes even when the body raises, `instances` copies original sources/matrices, `hit` raycasts and finds closest points, and `Update.of` captures depsgraph flags."""
    cube = _cube_object(scene)
    cube.location = (3.0, -2.0, 5.0)
    empty = bpy.data.objects.new("ProbeEmpty", None)
    scene.collection.objects.link(empty)
    depsgraph = bpy.context.evaluated_depsgraph_get()

    captured: list[bpy.types.Mesh] = []

    def abort_in_meshed() -> None:
        with meshed(cube, depsgraph) as held:
            captured.append(settled(held))
            assert len(captured[0].vertices) == 8
            raise RuntimeError("abort inside meshed")

    with pytest.raises(RuntimeError, match="abort inside meshed"):
        abort_in_meshed()
    with pytest.raises(ReferenceError):
        _ = len(captured[0].vertices)

    with meshed(empty, depsgraph) as empty_mesh:
        refused(empty_mesh, HostReason.REFUSED)

    copied = instances(depsgraph)
    cube_instances = tuple(item for item in copied if item.source == cube)
    (instance,) = cube_instances
    assert tuple(row[3] for row in instance.matrix[:3]) == pytest.approx((3.0, -2.0, 5.0))

    ray_hit = settled(hit(cube, depsgraph, Vector((0.0, 0.0, 5.0)), 10.0, Some(Vector((0.0, 0.0, -1.0)))))
    assert ray_hit.is_some()
    assert ray_hit.value.location == pytest.approx((0.0, 0.0, 1.0))
    assert ray_hit.value.normal == pytest.approx((0.0, 0.0, 1.0))

    ray_miss = settled(hit(cube, depsgraph, Vector((0.0, 0.0, 5.0)), 10.0, Some(Vector((0.0, 0.0, 1.0)))))
    assert ray_miss == NOTHING

    nearest = settled(hit(cube, depsgraph, Vector((4.0, 0.0, 0.0)), 10.0))
    assert nearest.is_some()
    assert nearest.value.location == pytest.approx((1.0, 0.0, 0.0))

    seen_updates: list[Update] = []

    def _capture(_scene: bpy.types.Scene, dg: bpy.types.Depsgraph) -> Ok[None]:
        seen_updates.extend(entry for item in dg.updates for entry in Update.of(item).to_list() if entry.handle == Handle.of(cube))
        return Ok(None)

    registered((DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=_capture),))
    cube.location.z = 9.0
    depsgraph.update()
    assert any(Change.TRANSFORM in entry.changes for entry in seen_updates)


def test_image_read_preserves_non_color_rows_and_refuses_multilayer_images(tmp_path: Path, camera_scene: bpy.types.Scene) -> None:
    """Read native rows into the supplied buffer and refuse Blender's multilayer image handle."""
    data_img = bpy.data.images.new("DataProbe", width=3, height=2, alpha=True, float_buffer=True)
    settled(written(data_img.colorspace_settings, ("name",), "Non-Color"))
    bottom_first = numpy.array(
        [[[0.05, 0.15, 0.25, 0.25], [0.35, 0.45, 0.55, 0.75], [0.65, 0.75, 0.85, 1.00]], [[0.10, 0.20, 0.30, 0.50], [0.40, 0.50, 0.60, 0.50], [0.70, 0.80, 0.90, 1.00]]], dtype=numpy.float32
    )
    data_img.pixels.foreach_set(bottom_first.reshape(-1))
    data_img.display_aspect = (2.0, 1.0)
    assert settled(aspect(data_img)) == pytest.approx(3.0)

    tag = settled(ImageTag.of(data_img))
    assert (tag.colorspace, tag.is_data) == ("Non-Color", True)

    buf = numpy.empty((2, 3, 4), dtype=numpy.float32)
    scenes_before = len(bpy.data.scenes)
    read_out = settled(read_pixels_into(data_img, buf))
    assert len(bpy.data.scenes) == scenes_before
    assert read_out is buf
    numpy.testing.assert_allclose(read_out, bottom_first, atol=1e-6)

    refused(Tag(space=Some("NoSuchColorSpaceXYZ")).applied(data_img), HostReason.REFUSED)
    settled(Tag(alpha=Some("PREMUL"), view_as_render=Some(True)).applied(data_img))
    assert (data_img.alpha_mode, data_img.use_view_as_render) == ("PREMUL", True)

    refused(load_imbuf(Path("relative.exr")), Reason.INVALID)

    multi_path = tmp_path / "layered.exr"
    configure_cycles_cpu(camera_scene, resolution=(8, 8))
    camera_scene.view_layers[0].use_pass_z = True
    settled(written(camera_scene.render.image_settings, ("media_type",), "MULTI_LAYER_IMAGE"))
    settled(written(camera_scene.render.image_settings, ("file_format",), "OPEN_EXR_MULTILAYER"))
    camera_scene.render.filepath = str(multi_path)
    assert bpy.ops.render.render(write_still=True) == {"FINISHED"}
    multi_img = bpy.data.images.load(str(multi_path))
    size = tuple(multi_img.size)
    assert multi_img.type == "MULTILAYER", size
    refused(ImageTag.of(multi_img), Reason.UNMET)
    refused(pixels(multi_img), Reason.UNMET)
