"""Write matte layers for the objects a picture shows."""

from pathlib import Path

import bpy
from expression import Ok
import numpy
import OpenImageIO

from rasm.blender_host.addons import Registered
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.documents import LayerGroup, PixelLayer
from rasm.rasters.files.images import emitted, Subimage
from rasm.rasters.files.multilayer import Multilayer
from rasm.render.capture.results import RENDER_ORIGINS
from rasm.render.delivery.mattes import matte_layering
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_document_holds_each_object_in_the_picture_over_its_own_pixels(registered: Registered, scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Leave out an object outside the frame, and keep one that a collection instance alone places in the scene."""
    mesh = bpy.data.meshes.new("Shared")
    hero, away, placed = (bpy.data.objects.new(name, mesh) for name in ("Hero", "Away", "Placed"))
    library = bpy.data.collections.new("Library")
    library.objects.link(placed)
    instance = bpy.data.objects.new("Instance", None)
    instance.instance_type, instance.instance_collection = "COLLECTION", library
    for item in (hero, away, instance):
        scene.collection.objects.link(item)
    hero.color, placed.color = (1.0, 0.0, 0.0, 1.0), (0.0, 1.0, 0.0, 1.0)

    layer = scene.view_layers[0].name
    plane = numpy.zeros((3, 4, 4), numpy.float32)
    codes = plane.view(numpy.uint32)[..., 0]
    codes[1, 1:3], plane[1, 1:3, 1] = 0x40000001, 1.0
    codes[2, 3], plane[2, 3, 1] = 0x40000002, 0.5
    spec = OpenImageIO.ImageSpec(4, 3, 4, OpenImageIO.FLOAT)
    spec.channelnames = tuple(f"{layer}.CryptoObject00.{channel}" for channel in "RGBA")
    spec.attribute("cryptomatte/abc1234/name", f"{layer}.CryptoObject")
    spec.attribute("cryptomatte/abc1234/manifest", '{"Hero": "40000001", "Placed": "40000002", "Away": "40000003"}')
    path = settled(emitted(tmp_path / "ranks.exr", lambda _output: (Subimage(spec=spec, pixels=lambda: Ok(plane)),)))

    document = settled(matte_layering.document(registered((RENDER_ORIGINS,)), scene, settled(Multilayer.read(path)), Depth.UINT8))

    (group,) = document.layers
    assert isinstance(group, LayerGroup)
    layers = {found.name: found for found in group.layers if isinstance(found, PixelLayer)}
    assert {name: (found.origin, found.alpha.tolist(), found.color.tolist()) for name, found in layers.items()} == {
        "Hero": ((1, 1), [[255, 255]], [255, 0, 0]),
        "Placed": ((3, 2), [[128]], [0, 255, 0]),
    }
    numpy.testing.assert_array_equal(document.composite[1:, 1:], [[[255, 0, 0, 255], [255, 0, 0, 255], [0, 0, 0, 0]], [[0, 0, 0, 0], [0, 0, 0, 0], [0, 255, 0, 128]]])
