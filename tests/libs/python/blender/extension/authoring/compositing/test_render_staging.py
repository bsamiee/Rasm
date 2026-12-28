"""Renders whose effects work a picture out between a frame's passes and its composite."""

from pathlib import Path
from typing import override

import bpy
from expression import Option, Some
import numpy
from numpy.typing import NDArray
import OpenImageIO
import pytest

from rasm.addons.operators.operator import Operator
from rasm.blender_host.addons import Registered
from rasm.blender_host.pixels import assert_pixels_close, read_exr
from rasm.blender_host.scenes import emission_plane, use_cycles
from rasm.compositing.effects.catalog import EffectCatalog, Phase, SceneEffects
from rasm.compositing.effects.color.tone import Curve, tone_curve, ToneCurve
from rasm.compositing.effects.declaration import CompositorEffect, Entry, Prepared, Stage, StagedEffect
from rasm.compositing.panels.effect_commands import EffectCommands
from rasm.compositing.preparation.render import StagedRender
from rasm.datablocks.operators import call_operator
from rasm.rasters.files.buffers import pixels
from rasm.records.faults import Outcome, Reason
from rasm.render.execution.render import RenderCall
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

STUDIO = "studio"

# --- [FIXTURES] -------------------------------------------------------------------------


class _Brightened(StagedEffect, frozen=True, kw_only=True):
    """Multiplies the light of the picture outside the compositor."""

    factor: float = 2.0

    @override
    def prepare(self, stage: Stage, /) -> Outcome[Option[Prepared]]:
        def multiplied(plane: NDArray[numpy.float32]) -> Option[Prepared]:
            image = OpenImageIO.ImageBuf(stage.image.spec())
            image.set_pixels(image.roi, plane * numpy.array((self.factor, self.factor, self.factor, 1.0), dtype=numpy.float32))
            return Some(image)

        return pixels(stage.image).map(multiplied)


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_prepared_picture_reaches_the_file_and_the_scene_returns_as_it_was(camera_scene: bpy.types.Scene, tmp_path: Path) -> None:
    """A wall of known light is written 2.5 times as bright, at the frame, through the camera and with the group the scene had before."""
    camera, frame, path = camera_scene.camera, camera_scene.render, tmp_path / "prepared.exr"
    assert camera is not None
    camera.location.z = 4.0
    _, light = emission_plane(camera_scene, size=8.0, name="Wall")
    light.default_value = (0.2, 0.4, 0.3, 1.0)
    use_cycles(camera_scene, resolution=(12, 8))
    frame.filepath, frame.use_lock_interface = str(path), False
    frame.image_settings.file_format, frame.image_settings.color_mode, frame.image_settings.color_depth = "OPEN_EXR", "RGBA", "32"
    camera_scene.frame_set(3, subframe=0.25)
    catalog = EffectCatalog(phases=(Phase(key="staged", members=(CompositorEffect(_Brightened),)),))
    entry = settled(SceneEffects(camera_scene, catalog, STUDIO).place(Entry(_Brightened(factor=2.5)))).owner
    assert isinstance(entry, bpy.types.SceneCompositorEffect)

    def held() -> tuple[object, ...]:
        return entry.node_group, camera_scene.camera, camera_scene.frame_current, camera_scene.frame_subframe, frame.engine, frame.use_lock_interface, frame.filepath

    before = held()
    assert [file.path for file in settled(StagedRender(catalog=catalog).render(camera_scene, RenderCall(write=True), namespace=STUDIO))] == [str(path)]
    assert_pixels_close(read_exr(path), numpy.full((8, 12, 4), (0.5, 1.0, 0.75, 1.0), dtype=numpy.float32), atol=1e-3)
    assert held() == before


@pytest.mark.parametrize("curve", [Curve.REINHARD, Curve.SIGMOID])
def test_a_scene_white_no_frame_can_give_stops_no_render(camera_scene: bpy.types.Scene, tmp_path: Path, curve: Curve) -> None:
    """The black frame a fade opens on has no brightest light, and a sigmoid has no scene white. Both are written with the values the curve states."""
    use_cycles(camera_scene, resolution=(8, 8), film_transparent=False)
    camera_scene.render.filepath = str(tmp_path / "opening.png")
    catalog = EffectCatalog(phases=(Phase(key="display", members=(tone_curve,)),))
    settled(SceneEffects(camera_scene, catalog, STUDIO).place(Entry(ToneCurve(curve=curve, measure_white=True))))
    (written,) = settled(StagedRender(catalog=catalog).render(camera_scene, RenderCall(write=True), namespace=STUDIO))
    assert Path(written.path).is_file()


def test_no_scene_white_is_measured_in_a_black_frame(registered: Registered, camera_scene: bpy.types.Scene) -> None:
    """The command that takes it from the picture entering the curve refuses, and the curve keeps the one it states."""
    use_cycles(camera_scene, resolution=(8, 8), film_transparent=False)
    commands = EffectCommands(catalog=EffectCatalog(phases=(Phase(key="display", members=(tone_curve,)),)))
    addon = registered((commands,))
    placed = settled(commands.on(addon, camera_scene).place(Entry(ToneCurve(curve=Curve.REINHARD))))
    before, (command,) = settled(placed.read()), tone_curve.registers
    assert isinstance(command, Operator)
    fault, *_ = refused(call_operator(addon.name(bpy.types.Operator, command.key), {"name": placed.owner.name}), Reason.FAILED, cause=RuntimeError)
    assert "a picture that holds light" in str(fault.cause)
    assert settled(placed.read()) == before
