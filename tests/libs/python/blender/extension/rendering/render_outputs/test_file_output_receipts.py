"""Compare compositor receipts with native multilayer files."""

from contextlib import ExitStack
from pathlib import Path

import bpy
from expression import NOTHING, Some

from rasm.blender_host.bench.scenes import attach_exr_compositor_sink
from rasm.blender_host.pixels import read_exr
from rasm.nodes.trees.links import linked_sockets
from rasm.render_jobs.outputs import Output
from rasm.render_outputs.files.nodes import FileItem, FileItems, FileLabels
from rasm.render_outputs.files.receipts import node_files, Written
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_multilayer_receipt_tracks_real_file_and_ignores_muted_outputs(camera_scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Match the written EXR and suppress receipts for muted links or nodes."""
    scene = camera_scene
    scene.render.resolution_x, scene.render.resolution_y, scene.render.resolution_percentage = 12, 8, 100
    node = attach_exr_compositor_sink(scene, directory=tmp_path, file_name="active")
    node.format.media_type = "MULTI_LAYER_IMAGE"
    node.format.file_format = "OPEN_EXR_MULTILAYER"
    layer = scene.view_layers[0].name
    namespace = "receipts"
    labels = FileLabels(layer=layer, output=Output.BEAUTY, channels={"R": "red"})
    items = FileItems(items={"beauty": FileItem(name="Image", socket_type="RGBA", label="Beauty")}, labels=labels)
    settled(items.apply(node, namespace, NOTHING, ExitStack()))
    tree = node.id_data
    assert isinstance(tree, bpy.types.CompositorNodeTree)
    source = next(node for node in tree.nodes if isinstance(node, bpy.types.NodeGroupInput))
    assert node.inputs is not None
    link = settled(linked_sockets(tree, source.outputs[0], node.inputs[0]))

    def receipts() -> tuple[Written, ...]:
        return settled(node_files(scene, node, scene.frame_current, namespace, Some(False)))

    link.is_muted = True
    assert not receipts()
    link.is_muted = False

    assert bpy.ops.render.render() == {"FINISHED"}
    (receipt,) = receipts()
    (file,) = tmp_path.glob("*.exr")
    assert Path(receipt.path) == file == tmp_path / "active.exr"
    assert (receipt.layer, receipt.output, dict(receipt.passes.items()), receipt.channels) == (Some(layer), Output.BEAUTY, {"Image": "Beauty"}, {"R": "red"})
    assert read_exr(file).shape == (8, 12, 4)

    node.mute = True
    node.file_name = "muted"
    assert bpy.ops.render.render() == {"FINISHED"}
    assert tuple(tmp_path.glob("*.exr")) == (file,)
    assert not receipts()
