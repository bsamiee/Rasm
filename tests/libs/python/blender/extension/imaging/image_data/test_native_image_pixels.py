"""Pixel transfers from single-layer images."""

from pathlib import Path

import bpy
from expression import Some
import numpy
import pytest

from rasm.datablocks.errors import HostReason
from rasm.image_data.pixels.arrays import aspect, pixels, read_pixels_into
from rasm.image_data.pixels.buffers import load_imbuf
from rasm.image_data.sources.tags import ImageTag, Tag
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_native_non_color_read_preserves_rows_and_reuses_the_destination() -> None:
    """Read into supplied storage without changing the source row order."""
    image = bpy.data.images.new("Data plane", width=3, height=2, alpha=True, float_buffer=True)
    image.colorspace_settings.name = "Non-Color"
    bottom_first = numpy.array(
        [[[0.05, 0.15, 0.25, 0.25], [0.35, 0.45, 0.55, 0.75], [0.65, 0.75, 0.85, 1.00]], [[0.10, 0.20, 0.30, 0.50], [0.40, 0.50, 0.60, 0.50], [0.70, 0.80, 0.90, 1.00]]], dtype=numpy.float32
    )
    image.pixels.foreach_set(memoryview(bottom_first.reshape(-1)))
    image.display_aspect = (2.0, 1.0)
    assert settled(aspect(image)) == pytest.approx(3.0)

    destination = numpy.empty((2, 3, 4), dtype=numpy.float32)
    assert settled(read_pixels_into(image, destination)) is destination
    numpy.testing.assert_array_equal(destination, bottom_first)

    refused(Tag(space=Some("NoSuchColorSpace")).applied(image), HostReason.REFUSED)
    settled(Tag(alpha=Some("PREMUL"), view_as_render=Some(True)).applied(image))
    tag = settled(ImageTag.of(image))
    assert (tag.colorspace, tag.is_data, tag.alpha_mode, image.use_view_as_render) == ("Non-Color", True, "PREMUL", True)


def test_native_multilayer_file_refuses_single_layer_access(tmp_path: Path, camera_scene: bpy.types.Scene) -> None:
    """The first access must recognize an unloaded multilayer EXR."""
    refused(load_imbuf(Path("relative.exr")), Reason.INVALID)

    output = tmp_path / "layered.exr"
    render = camera_scene.render
    render.engine = "CYCLES"
    camera_scene.cycles.device = "CPU"
    camera_scene.cycles.samples = 1
    render.resolution_x, render.resolution_y = 8, 8
    render.resolution_percentage = 100
    camera_scene.view_layers[0].use_pass_z = True
    render.image_settings.media_type = "MULTI_LAYER_IMAGE"
    render.image_settings.file_format = "OPEN_EXR_MULTILAYER"
    render.filepath = str(output)
    assert bpy.ops.render.render(write_still=True) == {"FINISHED"}
    image = bpy.data.images.load(str(output))
    refused(ImageTag.of(image), Reason.UNMET)
    assert image.type == "MULTILAYER"
    refused(pixels(image), Reason.UNMET)
