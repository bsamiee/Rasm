"""Native pass capture scoped to a requested view layer."""

from pathlib import Path

import bpy
from expression import Some
import numpy
import PyOpenColorIO

from rasm.blender_host.bench.scenes import emission_plane
from rasm.blender_host.plugin import Registered
from rasm.datablocks.rna.writes import written
from rasm.rasters.files.multilayer import Multilayer
from rasm.render_sessions.capture.passes import capture_passes
from rasm.render_sessions.capture.results import RENDER_ORIGINS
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
