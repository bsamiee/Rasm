"""Read Blender RGB Combined files as opaque RGBA in capture and replay."""

from contextlib import closing
from pathlib import Path

import bpy
from expression import Some
import numpy
import OpenImageIO
import PyOpenColorIO

from rasm.blender_host.pixels import image_handle
from rasm.rasters.files.multilayer import Multilayer
from rasm.render_sessions.capture.frames import combined_pass
from rasm.render_sessions.execution.engine import Tile
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_rgb_combined_capture_and_replay_preserve_hdr_channels(scene: bpy.types.Scene, tmp_path: Path, ocio_config: PyOpenColorIO.Config) -> None:
    """Decode peer-written RGB channels and supply opaque alpha in both read paths."""
    layer = scene.view_layers.new(f"{scene.view_layers[0].name}.Detail").name
    pixels = numpy.array([[[0.25, 0.5, 2.0], [1.0, 0.0, 0.75]], [[-0.125, 0.25, 0.875], [3.5, 0.625, 0.0]]], dtype=numpy.float32)
    channels = "BRG"
    path = tmp_path / "rgb.exr"
    header = OpenImageIO.ImageSpec(2, 2, len(channels), OpenImageIO.FLOAT)
    header.channelnames = tuple(f"{layer}.Combined.{channel}" for channel in channels)
    header.attribute("oiio:ColorSpace", ocio_config.getColorSpace(PyOpenColorIO.ROLE_SCENE_LINEAR).getName())
    with closing(image_handle(OpenImageIO.ImageOutput.create, str(path), str(path))) as writer:
        assert writer.open(str(path), header)
        assert writer.write_image(numpy.ascontiguousarray(pixels[..., [2, 0, 1]]))

    frame = settled(combined_pass(str(path), ocio_config, Some(layer)))
    tiles = settled(Multilayer.read(path).bind(lambda file: Tile.replayed(file, scene)))
    assert tuple(tiles) == (layer,)
    (tile,) = tiles[layer]
    assert len(tile.planes) == 1
    pass_, replayed = tile.planes[0]
    expected = numpy.concatenate((pixels, numpy.ones((2, 2, 1), dtype=numpy.float32)), axis=-1)

    assert (pass_.name, pass_.chanid, pass_.kind) == ("Combined", "RGBA", "COLOR")
    numpy.testing.assert_array_equal(frame.pixels, expected, strict=True)
    numpy.testing.assert_array_equal(replayed, expected, strict=True)
