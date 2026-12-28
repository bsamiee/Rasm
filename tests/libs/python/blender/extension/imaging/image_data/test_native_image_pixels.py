"""Pixel transfers from single-layer images."""

from pathlib import Path

import bpy
import numpy
import PyOpenColorIO
import pytest

from rasm.blender_host.scenes import use_cycles
from rasm.image_data.images import image_colorspace
from rasm.image_data.pixels import decode_pixels, display_aspect, read_pixels
from rasm.image_data.settings import ImageSettings
from rasm.rasters.errors import RasterReason
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_native_non_color_read_puts_the_top_row_first_in_supplied_storage() -> None:
    """Read into supplied storage with the top row first."""
    image = bpy.data.images.new("Data plane", width=3, height=2, alpha=True, float_buffer=True, is_data=True)
    bottom_first = numpy.array(
        [[[0.05, 0.15, 0.25, 0.25], [0.35, 0.45, 0.55, 0.75], [0.65, 0.75, 0.85, 1.00]], [[0.10, 0.20, 0.30, 0.50], [0.40, 0.50, 0.60, 0.50], [0.70, 0.80, 0.90, 1.00]]], dtype=numpy.float32
    )
    image.pixels.foreach_set(memoryview(bottom_first.reshape(-1)))
    image.display_aspect = (2.0, 1.0)
    assert settled(display_aspect(image)) == pytest.approx(3.0)

    destination = numpy.empty((2, 3, 4), dtype=numpy.float32)
    top_first = settled(read_pixels(image, out=destination))
    assert numpy.shares_memory(top_first, destination)
    numpy.testing.assert_array_equal(top_first, bottom_first[::-1])

    refused(ImageSettings(colorspace="NoSuchColorSpace").apply(image), RasterReason.INVALID_SPACE)
    settled(ImageSettings(alpha_mode="PREMUL", use_view_as_render=True).apply(image))
    space = settled(image_colorspace(image, PyOpenColorIO.GetCurrentConfig()))
    assert (space.getName(), space.isData(), image.alpha_mode, image.use_view_as_render) == ("Non-Color", True, "PREMUL", True)


def test_native_multilayer_file_refuses_single_layer_access(tmp_path: Path, camera_scene: bpy.types.Scene) -> None:
    """The first access must recognize an unloaded multilayer EXR."""
    refused(decode_pixels(Path("relative.exr")), Reason.INVALID)

    output = tmp_path / "layered.exr"
    render = camera_scene.render
    use_cycles(camera_scene, resolution=(8, 8), film_transparent=False)
    camera_scene.view_layers[0].use_pass_z = True
    render.image_settings.media_type = "MULTI_LAYER_IMAGE"
    render.image_settings.file_format = "OPEN_EXR_MULTILAYER"
    render.filepath = str(output)
    assert bpy.ops.render.render(write_still=True) == {"FINISHED"}
    image = bpy.data.images.load(str(output))
    refused(image_colorspace(image, PyOpenColorIO.GetCurrentConfig()), Reason.UNMET)
    assert image.type == "MULTILAYER"
    refused(read_pixels(image), Reason.UNMET)
