"""Captures and renders that leave the scene, its slots, and the scenes its compositor reads as they found them."""

from pathlib import Path

import bpy
from expression import Some
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.blender_host.bench.scenes import emission_plane, passthrough_sockets
from rasm.blender_host.pixels import read_exr
from rasm.blender_host.plugin import Registered
from rasm.datablocks.rna.writes import written
from rasm.rasters.files.multilayer import Multilayer
from rasm.render_sessions.capture.passes import capture_passes
from rasm.render_sessions.capture.results import RENDER_ORIGINS
from rasm.render_sessions.execution.render import NativeRenderer, RenderCall
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_capture_passes_reads_disabled_layers_depth_and_restores_the_scene(registered: Registered, camera_scene: bpy.types.Scene, tmp_path: Path, ocio_config: PyOpenColorIO.Config) -> None:
    """Read depth from a temporarily enabled view layer and restore scene settings."""
    identity = registered((RENDER_ORIGINS,))
    scene = camera_scene
    settings = scene.render
    settled(written(settings, ("engine",), "BLENDER_WORKBENCH"))
    settings.resolution_x, settings.resolution_y, settings.resolution_percentage = 12, 8, 100
    camera = scene.camera
    assert camera is not None
    assert isinstance(camera.data, bpy.types.Camera)
    camera.location.z = 5.0
    camera.data.type = "ORTHO"
    camera.data.ortho_scale = 2.0
    emission_plane(scene, size=6.0, name="Depth plane")
    scene.frame_set(3, subframe=0.25)
    requested = scene.view_layers.new("Selected")
    requested.use = False
    requested.use_pass_z = requested.use_pass_combined = False
    settings.filepath = "//artist_####.png"
    settings.use_stamp = True
    path = tmp_path / "selected_{frame}.exr"

    def render_state() -> tuple[object, ...]:
        return (
            tuple((layer.use, layer.use_pass_z, layer.use_pass_combined) for layer in scene.view_layers),
            settings.image_settings.file_format,
            settings.filepath,
            settings.use_stamp,
            settings.use_compositing,
        )

    original = render_state()

    settled(capture_passes(identity, scene, 7, path, ocio_config, subframe=0.5, layer=Some(requested.name), depth=True))

    file = settled(Multilayer.read(path))
    assert {layer.name for layer in file.layers} == {f"{requested.name}.Combined", f"{requested.name}.Depth"}
    depth = next(layer for layer in file.layers if layer.name == f"{requested.name}.Depth")
    assert len(depth.channels) == 1
    numpy.testing.assert_allclose(settled(file.plane(depth, depth.channels)), numpy.full((8, 12, 1), 5.0), atol=1e-3)
    assert int(file.parts[0].get_string_attribute("Frame")) == 7
    assert (scene.frame_current, scene.frame_subframe) == (3, 0.25)
    assert render_state() == original


def test_private_capture_keeps_the_picture_in_the_active_render_slot(registered: Registered, camera_scene: bpy.types.Scene, tmp_path: Path, ocio_config: PyOpenColorIO.Config) -> None:
    """Save the same picture from the viewed slot after a capture rendered the scene in another color."""
    identity = registered((RENDER_ORIGINS,))
    scene = camera_scene
    settings, shading = scene.render, scene.display.shading
    settled(written(settings, ("engine",), "BLENDER_WORKBENCH"))
    settings.resolution_x, settings.resolution_y, settings.resolution_percentage = 12, 8, 100
    settings.image_settings.file_format = "OPEN_EXR"
    shading.light, shading.color_type = "FLAT", "MATERIAL"
    assert scene.camera is not None
    scene.camera.location.z = 4.0
    panel, _ = emission_plane(scene, size=8.0, name="Panel")
    material = panel.active_material
    assert material is not None
    material.diffuse_color = (0.2, 0.4, 0.3, 1.0)

    settled(NativeRenderer().rendered(identity, scene, RenderCall(review=False)))
    image = scene.render_image
    assert image is not None

    def picture(name: str) -> NDArray[numpy.float32]:
        image.save_render(str(tmp_path / name), scene=scene)
        return read_exr(tmp_path / name)

    before, slots = picture("before.exr"), (len(image.render_slots), image.render_slots.active_index)
    material.diffuse_color = (0.8, 0.1, 0.6, 1.0)
    settled(capture_passes(identity, scene, scene.frame_current, tmp_path / "private.exr", ocio_config))

    assert float(before[4, 6, 1]) > 0.1
    numpy.testing.assert_array_equal(picture("after.exr"), before)
    assert (len(image.render_slots), image.render_slots.active_index) == slots


def test_render_returns_a_scene_its_compositor_reads_to_its_frame_and_camera(registered: Registered, camera_scene: bpy.types.Scene) -> None:
    """Render a scene at one frame while the scene behind its Render Layers node rests on another."""
    identity = registered((RENDER_ORIGINS,))
    scene, backdrop = camera_scene, bpy.data.scenes.new("Backdrop")
    resting, marked = (bpy.data.objects.new(name, bpy.data.cameras.new(name)) for name in ("Resting", "Marked"))
    backdrop.collection.objects.link(resting)
    backdrop.collection.objects.link(marked)
    backdrop.timeline_markers.new("Shot", frame=1).camera = marked
    backdrop.frame_set(9, subframe=0.5)
    backdrop.camera = resting

    tree = bpy.data.node_groups.new("Backdrop", bpy.types.CompositorNodeTree.__name__)
    passthrough_sockets(tree, "Image", bpy.types.NodeSocketColor)
    layers, output = tree.nodes.new(bpy.types.CompositorNodeRLayers.__name__), tree.nodes.new(bpy.types.NodeGroupOutput.__name__)
    assert isinstance(layers, bpy.types.CompositorNodeRLayers)
    layers.scene = backdrop
    tree.links.new(layers.outputs["Image"], output.inputs[0])
    scene.compositor_effects.new(name=tree.name).node_group = tree

    for rendered in (scene, backdrop):
        settled(written(rendered.render, ("engine",), "BLENDER_WORKBENCH"))
    scene.render.resolution_x, scene.render.resolution_y, scene.render.resolution_percentage = 12, 8, 100
    scene.frame_set(3)

    assert settled(NativeRenderer().rendered(identity, scene, RenderCall(review=False))) == {"FINISHED"}
    assert (backdrop.frame_current, backdrop.frame_subframe, backdrop.camera) == (9, 0.5, resting)
    assert (scene.frame_current, scene.camera is not None) == (3, True)
