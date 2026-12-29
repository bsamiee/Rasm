"""Pixels, color space and proxies of Blender images."""

from pathlib import Path

import bpy
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import pytest

from rasm.blender_host.pixels import assert_pixels_close, solid_frame
from rasm.blender_host.scenes import use_cycles
from rasm.image_data.images import image_colorspace, load_image, read_image, use_proxy
from rasm.image_data.pixels import decode_pixels, display_aspect, read_pixels, write_pixels
from rasm.image_data.settings import ImageSettings
from rasm.rasters.errors import RasterReason
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _second_frame(image: bpy.types.Image) -> bpy.types.ImageUser:
    """Select the second frame on a texture node."""
    tree = bpy.data.materials.new("Screen").node_tree
    assert tree is not None
    node = tree.nodes.new(bpy.types.ShaderNodeTexImage.__name__)
    assert isinstance(node, bpy.types.ShaderNodeTexImage)
    node.image, node.image_user.frame_current = image, 2
    return node.image_user


# --- [TESTS] ----------------------------------------------------------------------------


def test_rows_run_top_first_on_the_way_in_and_out() -> None:
    """Fill an image from one gray and one alpha channel, which Blender holds as RGBA with the bottom row first, and read it into storage of the caller's."""
    image = bpy.data.images.new("Plate", width=3, height=2, alpha=True, float_buffer=True)
    gray = numpy.linspace(1 / 16, 12 / 16, 12, dtype=numpy.float32).reshape(2, 3, 2)

    settled(write_pixels(image, gray, alpha_channel=1))

    expected = gray[..., (0, 0, 0, 1)]
    native = numpy.empty(expected.size, dtype=numpy.float32)
    image.pixels.foreach_get(native)
    numpy.testing.assert_array_equal(native.reshape(expected.shape)[::-1], expected)
    storage = numpy.empty(expected.shape, dtype=numpy.float32)
    read = settled(read_pixels(image, out=storage))
    assert numpy.shares_memory(read, storage)
    numpy.testing.assert_array_equal(read, expected)


def test_a_data_image_takes_an_alpha_mode_and_no_unknown_color_space() -> None:
    """State the shape of an image as shown, refuse a color space no configuration names, and keep data as data under other settings."""
    image = bpy.data.images.new("Data plane", width=3, height=2, alpha=True, float_buffer=True, is_data=True)
    image.display_aspect = (2.0, 1.0)
    assert settled(display_aspect(image)) == pytest.approx(3.0)

    refused(ImageSettings(colorspace="NoSuchColorSpace").apply(image), RasterReason.INVALID_SPACE)
    settled(ImageSettings(alpha_mode="PREMUL", use_view_as_render=True).apply(image))
    space = settled(image_colorspace(image, PyOpenColorIO.GetCurrentConfig()))
    assert (space.getName(), space.isData(), image.alpha_mode, image.use_view_as_render) == ("Non-Color", True, "PREMUL", True)


def test_a_multilayer_file_is_no_single_picture(tmp_path: Path, camera_scene: bpy.types.Scene) -> None:
    """Recognize a multilayer render at the first look, before Blender has read more than its name, and refuse a path that depends on where Blender started."""
    refused(decode_pixels(Path("relative.exr")), Reason.INVALID)
    render = camera_scene.render
    use_cycles(camera_scene, resolution=(8, 8))
    camera_scene.view_layers[0].use_pass_z = True
    render.image_settings.media_type, render.image_settings.file_format = "MULTI_LAYER_IMAGE", "OPEN_EXR_MULTILAYER"
    render.filepath = str(tmp_path / "layered.exr")
    assert bpy.ops.render.render(write_still=True) == {"FINISHED"}
    image = bpy.data.images.load(render.filepath)
    refused(image_colorspace(image, PyOpenColorIO.GetCurrentConfig()), Reason.UNMET)
    assert image.type == "MULTILAYER"
    refused(read_pixels(image), Reason.UNMET)


def test_a_broken_file_has_no_color_space_until_it_is_mended(tmp_path: Path) -> None:
    """Load an empty file, then write a picture there and reload it."""
    path, config = tmp_path / "image.png", PyOpenColorIO.GetCurrentConfig()
    path.touch()
    image = bpy.data.images.load(str(path))
    refused(image_colorspace(image, config), Reason.ABSENT)

    source = bpy.data.images.new("Source", width=2, height=3)
    source.file_format, source.filepath_raw = "PNG", str(path)
    source.save()
    image.reload()

    assert tuple(image.size) == (2, 3)
    assert settled(image_colorspace(image, config)).getName() == image.colorspace_settings.name


def test_a_proxy_holds_every_frame_of_a_sequence(tmp_path: Path, ocio_config: PyOpenColorIO.Config) -> None:
    """Show the second frame from copies at most 5 pixels a side, rounded up, and from the plates again once the artist goes back. Plates within the size are read as they are."""
    first = tmp_path / "plate_0001.png"
    for frame, shade in enumerate((0.25, 0.75), 1):
        plate = ImageFile(pixels=solid_frame((5, 10), shade), colorspace="sRGB")
        settled(plate.written(first.with_stem(f"plate_{frame:04}"), Storage(depth=Depth.UINT8), {}, ocio_config))
    image = settled(load_image(first, ImageSettings(source="SEQUENCE")))
    second_frame = _second_frame(image)

    def shown() -> NDArray[numpy.float32]:
        return settled(read_image(image, ocio_config, working="sRGB", image_user=second_frame)).pixels

    assert settled(use_proxy(image, 16, ocio_config)) is None
    assert Path(image.filepath) == first
    proxy = settled(use_proxy(image, 5, ocio_config))
    assert proxy is not None
    assert Path(image.filepath) == proxy != first
    assert_pixels_close(shown(), solid_frame((3, 5), 0.75), atol=0.01)

    settled(use_proxy(image))
    assert Path(image.filepath) == first
    assert_pixels_close(shown(), solid_frame((5, 10), 0.75), atol=0.01)


def test_a_sequence_loads_before_its_first_frame_is_there(tmp_path: Path, ocio_config: PyOpenColorIO.Config) -> None:
    """Show a folder still to be filled, then the second frame once something wrote it."""
    image = settled(load_image(tmp_path / "plate_0001.png", ImageSettings(colorspace="sRGB", source="SEQUENCE")))
    second_frame = _second_frame(image)
    refused(read_image(image, ocio_config, working="sRGB", image_user=second_frame), Reason.ABSENT)

    plate = ImageFile(pixels=solid_frame((8, 12), 0.75), colorspace="sRGB")
    settled(plate.written(tmp_path / "plate_0002.png", Storage(depth=Depth.UINT8), {}, ocio_config))
    image.reload()

    loaded = settled(read_image(image, ocio_config, working="sRGB", image_user=second_frame))
    assert_pixels_close(loaded.pixels, plate.pixels, atol=0.01)
