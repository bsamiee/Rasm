"""Frames drawn on another machine and shown by the compositor from their folder."""

from pathlib import Path

import bpy
from expression.collections import seq
import numpy
import OpenImageIO

from rasm.blender_host.pixels import assert_pixels_close, read_exr
from rasm.blender_host.scenes import emission_plane, use_cycles
from rasm.compositing.effects.catalog import EffectCatalog, Phase, SceneEffects
from rasm.compositing.effects.declaration import Entry
from rasm.compositing.effects.drawn import film_burn, FilmBurn
from rasm.render.execution.render import render, RenderCall
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_blender_shows_the_file_of_a_frame_and_the_entering_picture_without_one(camera_scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Frame 3 takes the values of file 3 as they stand, from the moment it is there. Blender gives a missing file no size, so the wall shows before that and at frame 4."""
    wall, stored, shot, folder = (0.2, 0.4, 0.3, 1.0), (0.1, 0.7, 0.5, 1.0), tmp_path / "shot.exr", tmp_path / "burn"
    assert camera_scene.camera is not None
    camera_scene.camera.location.z = 4.0
    _, light = emission_plane(camera_scene, size=8.0, name="Wall")
    light.default_value = wall
    use_cycles(camera_scene, resolution=(12, 8))
    frame = camera_scene.render
    frame.filepath = str(shot)
    frame.image_settings.file_format, frame.image_settings.color_mode, frame.image_settings.color_depth = "OPEN_EXR", "RGBA", "32"
    catalog = EffectCatalog(phases=(Phase(key="finish", members=(film_burn,)),))
    settled(SceneEffects(camera_scene, catalog, "studio").place(Entry(FilmBurn(folder=str(folder)))))

    def assert_shown(number: int, color: tuple[float, float, float, float]) -> None:
        camera_scene.frame_set(number)
        settled(render(camera_scene, RenderCall(write=True), namespace="studio"))
        assert_pixels_close(read_exr(shot), numpy.full((8, 12, 4), color, dtype=numpy.float32), atol=1e-3, label=f"frame {number}")

    assert_shown(3, wall)
    folder.mkdir()
    file = OpenImageIO.ImageBuf(numpy.full((8, 12, 4), stored, dtype=numpy.float32))
    assert file.write(str(folder / "0003.exr")), file.geterror()
    seq.iter(lambda image: image.reload())(image for image in bpy.data.images if image.source == "SEQUENCE")
    assert_shown(3, stored)
    assert_shown(4, wall)
