"""Native UI callback lifetimes across file reload, undo, and unregistration."""

from collections.abc import Callable, Generator
from contextlib import contextmanager
from types import ModuleType

import bpy
from expression import Ok, Option, Some
import pytest

from rasm.addons.lifecycle.callbacks import Subscription, Timer
from rasm.addons.registration.declarations import Registration
from rasm.blender_host.events import UiPump
from rasm.blender_host.plugin import BlendFile
from rasm.datablocks.rna.messages import publish_rna
from rasm.editors.drawing.canvas import Canvas
from rasm.editors.drawing.overlays import Overlay, RedrawSignal
from rasm.editors.screens.areas import AreaQuery
from rasm.editors.theme import Metrics
from rasm.records.faults import Outcome
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


def _active_scene() -> bpy.types.Scene:
    scene = bpy.context.scene
    assert scene is not None
    return scene


@contextmanager
def _watching(addon: ModuleType, ui_pump: UiPump, /) -> Generator[tuple[Callable[[int], Generator[float]], RedrawSignal, Callable[[], tuple[int, int, int]]]]:
    notified: list[int] = []
    drawn: list[tuple[int, int]] = []
    ticks: list[int] = []
    revision = 0

    def changed() -> Outcome[None]:
        notified.append(_active_scene().frame_current)
        return Ok(None)

    def tick() -> Outcome[Option[float]]:
        ticks.append(_active_scene().frame_current)
        return Ok(Some(0.0))

    def read(_metrics: Metrics) -> Outcome[Option[tuple[int, int]]]:
        return Ok(Some((_active_scene().frame_current, revision)))

    def paint(value: tuple[int, int], _canvas: Canvas) -> None:
        drawn.append(value)

    query = AreaQuery(space=bpy.types.SpaceView3D)
    setting = bpy.types.Scene.bl_rna.properties["frame_current"]
    binding = Subscription(owner=bpy.types.Scene, setting=setting, body=changed)
    signal = RedrawSignal()
    overlay = Overlay(area=query, read=read, draw=paint, triggers=((bpy.types.Scene, setting.identifier), signal), respect_overlays=False)

    def observe(value: int) -> Generator[float]:
        nonlocal revision
        _active_scene().frame_current = value
        yield from ui_pump.until(lambda: value in notified and (value, revision) in drawn and ticks.count(value) >= 2, describe=lambda: (notified, drawn, ticks[-5:]))
        revision += 1
        expected = (value, revision)
        assert expected not in drawn
        settled(signal.fired())
        yield from ui_pump.until(lambda: expected in drawn, describe=lambda: drawn)

    with Registration(addon.__name__, (overlay, binding, Timer(body=tick))).opened() as enabled:
        settled(enabled)
        yield observe, signal, lambda: (len(notified), len(drawn), len(ticks))


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.blender_ui
def test_callbacks_survive_file_reload(addon: ModuleType, ui_pump: UiPump, blend_file: BlendFile) -> Generator[float]:
    """`Subscription`, `Timer`, and `Overlay` + `Signal` fire before and after `.blend` save and reopen."""
    with _watching(addon, ui_pump) as (observe, _, counts):
        yield from observe(17)
        before = counts()[0]
        publish_rna((bpy.types.Scene, "frame_current"))
        yield from ui_pump.until(lambda: counts()[0] > before, describe=counts)
        blend_file.save()
        _active_scene().frame_current = 19
        assert blend_file.open().frame_current == 17
        yield from observe(23)


@pytest.mark.blender_ui
def test_callbacks_survive_undo(addon: ModuleType, ui_pump: UiPump, scene: bpy.types.Scene) -> Generator[float]:
    """`Subscription`, `Timer`, and `Overlay` remain live after `ed.undo_push()` and `ed.undo()`."""
    obj = bpy.data.objects.new("UndoProbe", None)
    obj.location.z = 2.0
    scene.collection.objects.link(obj)
    name = obj.name

    with _watching(addon, ui_pump) as (observe, _, _):
        yield from observe(11)
        assert bpy.ops.ed.undo_push(message="Before move") == {"FINISHED"}
        obj.location.z = 13.0
        assert bpy.ops.ed.undo_push(message="After move") == {"FINISHED"}
        assert bpy.ops.ed.undo() == {"FINISHED"}
        assert bpy.data.objects[name].location.z == pytest.approx(2.0)
        yield from observe(29)


@pytest.mark.blender_ui
def test_callbacks_silent_after_unregister(addon: ModuleType, ui_pump: UiPump, blend_file: BlendFile) -> Generator[float]:
    """Closing `Registration` silences `Subscription`, `Timer`, and `Overlay` both immediately and after `.blend` reload."""
    with _watching(addon, ui_pump) as (observe, signal, counts):
        yield from observe(7)
        blend_file.save()

    before = counts()

    def verify_silent(target_frame: int) -> Generator[float]:
        with _watching(addon, ui_pump) as (observe, _, _):
            settled(signal.fired())
            yield from observe(target_frame)
            assert counts() == before

    yield from verify_silent(37)
    blend_file.open()
    yield from verify_silent(41)
