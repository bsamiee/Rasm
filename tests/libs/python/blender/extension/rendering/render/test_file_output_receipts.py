"""Compare compositor receipts with native multilayer files."""

from contextlib import ExitStack
from pathlib import Path

import bpy

from rasm.blender_host.pixels import read_exr
from rasm.blender_host.scenes import add_file_output
from rasm.nodes.trees.links import new_link
from rasm.render.execution.render import render
from rasm.render.files.nodes import FileItem, FileItems, FileLabels
from rasm.render.files.written import Written
from rasm.render_jobs.outputs import Output
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_multilayer_receipt_tracks_real_file_and_ignores_muted_outputs(camera_scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Match the written EXR and suppress receipts for muted links or nodes."""
    scene = camera_scene
    scene.render.resolution_x, scene.render.resolution_y, scene.render.resolution_percentage = 12, 8, 100
    node = add_file_output(scene, tmp_path, file_name="active")
    node.format.media_type, node.format.file_format = "MULTI_LAYER_IMAGE", "OPEN_EXR_MULTILAYER"
    layer = scene.view_layers[0].name
    labels = FileLabels(layer=layer, output=Output.BEAUTY, channels={"R": "red"})
    items = FileItems(items={"beauty": FileItem(name="Image", socket_type="RGBA", label="Beauty")}, labels=labels)
    settled(items.apply(node, "receipts", None, ExitStack()))
    tree = node.id_data
    assert isinstance(tree, bpy.types.CompositorNodeTree)
    source = next(held for held in tree.nodes if isinstance(held, bpy.types.NodeGroupInput))
    assert node.inputs is not None
    link = settled(new_link(tree, source.outputs[0], node.inputs[0]))

    def receipts() -> tuple[Written, ...]:
        return settled(render(scene, namespace="receipts"))

    (receipt,) = receipts()
    (file,) = tmp_path.glob("*.exr")
    assert Path(receipt.path) == file == tmp_path / "active.exr"
    assert (receipt.layer, receipt.output, dict(receipt.passes.items()), receipt.channels) == (layer, Output.BEAUTY, {"Image": "Beauty"}, {"R": "red"})
    assert read_exr(file).shape == (8, 12, 4)

    link.is_muted = True
    assert not receipts()
    link.is_muted, node.mute, node.file_name = False, True, "muted"
    assert not receipts()
    assert tuple(tmp_path.glob("*.exr")) == (file,)
