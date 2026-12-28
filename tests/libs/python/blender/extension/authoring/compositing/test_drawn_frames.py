"""Frames a native operation drew, stored beside the shot and shown by the compositor, with a library of the suite's in place of the Mac's."""

from pathlib import Path
from types import SimpleNamespace
from typing import Annotated, ClassVar, override
from unittest.mock import create_autospec

import bpy
from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
import pytest

from rasm.bindings.metal import Queue, Texture
from rasm.blender_host.pixels import assert_pixels_close, read_exr
from rasm.blender_host.scenes import emission_plane, use_cycles
from rasm.compositing.effects import drawn
from rasm.compositing.effects.catalog import EffectCatalog, Phase, SceneEffects
from rasm.compositing.effects.declaration import CompositorEffect, Entry, Stage
from rasm.compositing.effects.drawn import contour_halftone, datamosh, Drawing, DrawnEffect, film_burn
from rasm.compositing.effects.entries import PlacedEffect
from rasm.compositing.preparation.render import StagedRender
from rasm.nodes.expressions.values import Input
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import NonNegative
from rasm.render.execution.render import render, RenderCall
from rasm.testing.outcomes import refused, settled
from rasm.visual_effects.library import EffectLibrary
from rasm.visual_effects.operations import Operation, Stream

# --- [VALUES] ---------------------------------------------------------------------------

STUDIO = "studio"

# --- [FIXTURES] -------------------------------------------------------------------------


class _Dimmed(DrawnEffect, frozen=True, kw_only=True):
    """Takes light from the picture for as long as it runs."""

    seconds: Annotated[Input[NonNegative], msgspec.Meta(description="Time it has run")] = 1.0
    left: Annotated[float, msgspec.Meta(description="Share of the light that stays")] = 0.5

    @override
    def started(self, frame: Input[float], /) -> Input[float]:
        return self.seconds

    @override
    def drawing(self, stage: Stage, picture: NDArray[numpy.float32], before: NDArray[numpy.float32] | None, queue: Queue, /) -> Outcome[Drawing]:
        rows, columns, _ = picture.shape
        return queue.upload(picture).map(lambda entering: Drawing(operation=Operation(name="dimming", record={"left": self.left}, size=(columns, rows), inputs={"picture": entering})))


class _Following(_Dimmed, frozen=True, kw_only=True):
    """Goes on from the frame before."""

    keeps: ClassVar[bool] = True

    @override
    def started(self, frame: Input[float], /) -> Input[float]:
        return frame


@pytest.fixture
def library(monkeypatch: pytest.MonkeyPatch) -> EffectLibrary:
    """Library that takes the light an operation states from its picture."""

    def texture(values: NDArray[numpy.float32]) -> Texture:
        return Texture(native=1, backing=None, shape=values.shape, read=lambda: values)

    def dimmed(operation: Operation) -> Outcome[tuple[dict[str, Texture], ...]]:
        entering, left = operation.inputs["picture"], operation.record["left"]
        assert isinstance(entering, Texture)
        assert isinstance(left, float)
        return Ok(({"picture": texture(entering.read().astype(numpy.float32) * numpy.array((left, left, left, 1.0), dtype=numpy.float32))},))

    queue, held = create_autospec(Queue, instance=True), create_autospec(EffectLibrary, instance=True)
    queue.upload.side_effect = lambda values: Ok(texture(values))
    held.native = SimpleNamespace(queue=queue)
    held.draw.side_effect = dimmed
    held.create_stream.side_effect = lambda: Ok(create_autospec(Stream, instance=True))
    monkeypatch.setattr(drawn, "open_library", lambda: Ok(held))
    return held


@pytest.fixture
def wall(camera_scene: bpy.types.Scene, tmp_path: Path) -> bpy.types.Scene:
    """Scene of a wall of known light, written to `shot.exr` in the case's folder."""
    assert camera_scene.camera is not None
    camera_scene.camera.location.z = 4.0
    _, light = emission_plane(camera_scene, size=8.0, name="Wall")
    light.default_value = (0.2, 0.4, 0.3, 1.0)
    use_cycles(camera_scene, resolution=(12, 8))
    frame = camera_scene.render
    frame.filepath = str(tmp_path / "shot.exr")
    frame.image_settings.file_format, frame.image_settings.color_mode, frame.image_settings.color_depth = "OPEN_EXR", "RGBA", "32"
    return camera_scene


def _placed[E: DrawnEffect](scene: bpy.types.Scene, record: E, /) -> tuple[PlacedEffect[E], StagedRender]:
    catalog = EffectCatalog(phases=(Phase(key="finish", members=(CompositorEffect(type(record)),)),))
    return settled(SceneEffects(scene, catalog, STUDIO).place(Entry(record))), StagedRender(catalog=catalog)


def _assert_lit(scene: bpy.types.Scene, share: float, /) -> None:
    expected = numpy.full((8, 12, 4), (0.2 * share, 0.4 * share, 0.3 * share, 1.0), dtype=numpy.float32)
    assert_pixels_close(read_exr(Path(scene.render.filepath)), expected, atol=1e-3)


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.usefixtures("library")
def test_a_stored_frame_shows_in_every_later_render(wall: bpy.types.Scene, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """A machine that cannot draw renders the frame another drew, so does the compositor alone, and a frame nobody drew shows the picture that enters."""
    placed, staged = _placed(wall, _Dimmed(folder=str(tmp_path / "dimmed")))
    call = RenderCall(write=True)
    wall.frame_set(3)
    settled(staged.render(wall, call, namespace=STUDIO))
    _assert_lit(wall, 0.5)
    assert [file.name for file in (tmp_path / "dimmed").iterdir()] == ["0003.exr"]

    monkeypatch.setattr(drawn, "open_library", lambda: Error(Fault.of(Reason.ABSENT, "this machine", member="Metal 4 device")))
    settled(staged.render(wall, call, namespace=STUDIO))
    _assert_lit(wall, 0.5)
    settled(render(wall, call, namespace=STUDIO))
    _assert_lit(wall, 0.5)

    wall.frame_set(4)
    settled(render(wall, call, namespace=STUDIO))
    _assert_lit(wall, 1.0)
    wall.frame_set(3)
    settled(placed.change(lambda held: Ok(msgspec.structs.replace(held, seconds=0.0))))
    settled(staged.render(wall, call, namespace=STUDIO))
    _assert_lit(wall, 1.0)


@pytest.mark.usefixtures("library")
def test_a_changed_control_is_never_answered_with_the_old_frame(wall: bpy.types.Scene, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """The frame is drawn again where that can be done, and refused elsewhere."""
    placed, staged = _placed(wall, _Dimmed(folder=str(tmp_path / "dimmed")))
    call = RenderCall(write=True)
    settled(staged.render(wall, call, namespace=STUDIO))
    settled(placed.change(lambda held: Ok(msgspec.structs.replace(held, left=0.25))))
    settled(staged.render(wall, call, namespace=STUDIO))
    _assert_lit(wall, 0.25)

    settled(placed.change(lambda held: Ok(msgspec.structs.replace(held, left=0.75))))
    monkeypatch.setattr(drawn, "open_library", lambda: Error(Fault.of(Reason.ABSENT, "this machine", member="Metal 4 device")))
    refused(staged.render(wall, call, namespace=STUDIO), Reason.UNMET)


def test_frames_that_go_on_from_each_other_are_drawn_in_order_or_loaded(wall: bpy.types.Scene, library: EffectLibrary, tmp_path: Path) -> None:
    """One stream runs through the shot. Its last frame then renders alone, until a frame before it was drawn from something else."""
    wall.frame_start, wall.frame_end = 1, 3
    placed, staged = _placed(wall, _Following(folder=str(tmp_path / "following")))
    settled(staged.render(wall, RenderCall(frames=range(1, 4)), namespace=STUDIO))
    assert library.create_stream.call_count == 1

    wall.frame_set(3)
    settled(staged.render(wall, RenderCall(write=True), namespace=STUDIO))
    _assert_lit(wall, 0.5)

    settled(placed.change(lambda held: Ok(msgspec.structs.replace(held, left=0.25))))
    settled(staged.render(wall, RenderCall(frames=range(1, 3)), namespace=STUDIO))
    settled(placed.change(lambda held: Ok(msgspec.structs.replace(held, left=0.5))))
    refused(staged.render(wall, RenderCall(write=True), namespace=STUDIO), Reason.UNMET)


@pytest.mark.parametrize("effect", [film_burn, datamosh, contour_halftone])
def test_an_effect_shows_the_picture_that_enters_until_its_first_frame_is_drawn(wall: bpy.types.Scene, tmp_path: Path, effect: CompositorEffect) -> None:
    """An artist places it with a folder that is still to be made."""
    settled(SceneEffects(wall, EffectCatalog(phases=(Phase(key="finish", members=(effect,)),)), STUDIO).place(Entry(effect.record(folder=str(tmp_path / "drawn")))))
    settled(render(wall, RenderCall(write=True), namespace=STUDIO))
    _assert_lit(wall, 1.0)
