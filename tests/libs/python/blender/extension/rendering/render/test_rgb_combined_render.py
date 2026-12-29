"""Read Blender RGB Combined files as opaque RGBA in capture and replay."""

from contextlib import closing
from pathlib import Path

import bpy
import numpy
import OpenImageIO
import PyOpenColorIO

from rasm.rasters.files.multilayer import Multilayer
from rasm.render.capture.frames import combined_pass
from rasm.render.execution.replay import stored_layers, StoredTile
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_rgb_combined_capture_and_replay_preserve_hdr_channels(scene: bpy.types.Scene, tmp_path: Path, ocio_config: PyOpenColorIO.Config) -> None:
    """Decode peer-written RGB as opaque RGBA and replay both tiles when the layer names come from one iterator."""
    layer = scene.view_layers.new(f"{scene.view_layers[0].name}.Detail").name
    pixels = numpy.array([[[0.25, 0.5, 2.0], [1.0, 0.0, 0.75]], [[-0.125, 0.25, 0.875], [3.5, 0.625, 0.0]]], dtype=numpy.float32)
    channels = "BRG"
    path = tmp_path / "rgb.exr"
    header = OpenImageIO.ImageSpec(2, 2, len(channels), OpenImageIO.FLOAT)
    header.channelnames = tuple(f"{layer}.Combined.{channel}" for channel in channels)
    header.attribute("oiio:ColorSpace", ocio_config.getCanonicalName(PyOpenColorIO.ROLE_SCENE_LINEAR))
    output = OpenImageIO.ImageOutput.create(str(path))
    assert output is not None, OpenImageIO.geterror()
    with closing(output) as writer:
        assert writer.open(str(path), header)
        assert writer.write_image(numpy.ascontiguousarray(pixels[..., [2, 0, 1]]))

    frame = settled(combined_pass(path, ocio_config, layer=layer))
    expected = numpy.concatenate((pixels, numpy.ones((2, 2, 1), dtype=numpy.float32)), axis=-1)
    numpy.testing.assert_array_equal(frame.pixels, expected, strict=True)

    file = settled(Multilayer.read(path))
    tiles = (StoredTile(file=file), StoredTile(file=file, x=2, window=OpenImageIO.ROI(1, 2, 0, 2)))
    layers = stored_layers((held.name for held in scene.view_layers), tiles)
    assert tuple(layers) == (layer,)
    passes = layers[layer]
    for tile, (x, rgba) in zip(map(settled, passes.tiles(passes.names)), ((0, expected), (2, expected[:, 1:])), strict=True):
        assert (tile.x, tile.y) == (x, 0)
        ((held, replayed),) = tile.planes
        assert (held.name, held.chanid, held.kind) == ("Combined", "RGBA", "COLOR")
        numpy.testing.assert_array_equal(replayed, rgba, strict=True)
