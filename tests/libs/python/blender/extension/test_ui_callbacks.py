"""Native UI callback lifetimes across file reload, undo, and unregistration."""

from collections.abc import Generator
from pathlib import Path
from types import ModuleType

import bpy
from expression import Ok, Option, Some
import pytest

from rasm.blender.data.lifecycle.registration import Registration, Subscription, Timer
from rasm.blender.ui.drawing.canvas import Canvas, Rect
from rasm.blender.ui.drawing.handlers import Drawing, DrawingPart, Overlay, Signal
from rasm.blender.ui.resources.theme import Metrics
from rasm.blender.ui.screens.areas import AreaQuery
from rasm.blender_host.events import UiPump
from rasm.records.faults import Outcome
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _frame() -> int:
    assert bpy.context.scene is not None
    return bpy.context.scene.frame_current


def _set_frame(value: int) -> None:
    assert bpy.context.scene is not None
    bpy.context.scene.frame_current = value


def _callback_bundle() -> tuple[list[int], list[tuple[int, int]], list[int], list[int], Signal, Overlay[tuple[int, int]], Subscription, Timer]:
    notified: list[int] = []
    drawn: list[tuple[int, int]] = []
    ticks: list[int] = []
    marker = [0]

    def changed() -> Outcome[None]:
        notified.append(_frame())
        return Ok(None)

    def tick() -> Outcome[Option[float]]:
        ticks.append(_frame())
        return Ok(Some(0.0))

    def read(_metrics: Metrics) -> Outcome[Option[tuple[int, int]]]:
        return Ok(Some((_frame(), marker[0])))

    def paint(value: tuple[int, int], canvas: Canvas) -> None:
        canvas.frame(Rect(x=12, y=16, width=28, height=20), (0.1, 0.4, 0.8, 1.0), (0.8, 0.4, 0.1, 1.0), radius=3.0)
        drawn.append(value)

    query = AreaQuery(space=bpy.types.SpaceView3D)
    setting = bpy.types.Scene.bl_rna.properties["frame_current"]
    binding = Subscription(owner=bpy.types.Scene, setting=setting, body=changed)
    signal = Signal()
    overlay = Overlay(drawing=Drawing(area=query, part=DrawingPart(read=read, drawn=paint), refreshes=((bpy.types.Scene, setting.identifier), signal)), respect_overlays=False)
    return notified, drawn, ticks, marker, signal, overlay, binding, Timer(body=tick)


def _observe(ui_pump: UiPump, value: int, notified: list[int], drawn: list[tuple[int, int]], ticks: list[int], marker: list[int], signal: Signal) -> Generator[float]:
    _set_frame(value)
    yield from ui_pump.until(lambda: value in notified and (value, marker[0]) in drawn and ticks.count(value) >= 2, describe=lambda: (notified, drawn, ticks[-5:]))
    marker[0] += 1
    settled(signal.fired())
    yield from ui_pump.until(lambda: (value, marker[0]) in drawn, describe=lambda: drawn)


@pytest.mark.blender_ui
@pytest.mark.parametrize("saved_frame", [17, 31])
def test_callbacks_survive_file_reload(addon: ModuleType, ui_pump: UiPump, tmp_path: Path, saved_frame: int) -> Generator[float]:
    """`Subscription`, `Timer`, and `Overlay` + `Signal` fire before and after `.blend` save and reopen."""
    notified, drawn, ticks, marker, signal, overlay, binding, timer = _callback_bundle()
    blend = tmp_path / "callback_reload.blend"

    with Registration(addon.__name__, (overlay, binding, timer)).opened() as enabled:
        settled(enabled)
        yield from _observe(ui_pump, saved_frame, notified, drawn, ticks, marker, signal)
        assert bpy.ops.wm.save_as_mainfile(filepath=str(blend)) == {"FINISHED"}
        _set_frame(saved_frame + 2)
        assert bpy.ops.wm.open_mainfile(filepath=str(blend)) == {"FINISHED"}
        assert _frame() == saved_frame
        yield from _observe(ui_pump, saved_frame + 6, notified, drawn, ticks, marker, signal)


@pytest.mark.blender_ui
def test_callbacks_survive_undo(addon: ModuleType, ui_pump: UiPump, scene: bpy.types.Scene) -> Generator[float]:
    """`Subscription`, `Timer`, and `Overlay` remain live after `ed.undo_push()` and `ed.undo()`."""
    notified, drawn, ticks, marker, signal, overlay, binding, timer = _callback_bundle()
    obj = bpy.data.objects.new("UndoProbe", None)
    obj.location.z = 2.0
    scene.collection.objects.link(obj)

    with Registration(addon.__name__, (overlay, binding, timer)).opened() as enabled:
        settled(enabled)
        yield from _observe(ui_pump, 11, notified, drawn, ticks, marker, signal)
        assert bpy.ops.ed.undo_push(message="Before move") == {"FINISHED"}
        bpy.data.objects["UndoProbe"].location.z = 13.0
        assert bpy.ops.ed.undo_push(message="After move") == {"FINISHED"}
        assert bpy.ops.ed.undo() == {"FINISHED"}
        assert bpy.data.objects["UndoProbe"].location.z == pytest.approx(2.0)
        yield from _observe(ui_pump, 29, notified, drawn, ticks, marker, signal)


@pytest.mark.blender_ui
def test_callbacks_silent_after_unregister(addon: ModuleType, ui_pump: UiPump, tmp_path: Path) -> Generator[float]:
    """Closing `Registration` silences `Subscription`, `Timer`, and `Overlay` both immediately and after `.blend` reload."""
    notified, drawn, ticks, marker, signal, overlay, binding, timer = _callback_bundle()
    blend = tmp_path / "callback_silent.blend"

    with Registration(addon.__name__, (overlay, binding, timer)).opened() as enabled:
        settled(enabled)
        yield from _observe(ui_pump, 7, notified, drawn, ticks, marker, signal)
        assert bpy.ops.wm.save_as_mainfile(filepath=str(blend)) == {"FINISHED"}

    before = (len(notified), len(drawn), len(ticks))

    def verify_silent(target_frame: int) -> Generator[float]:
        notes, draws, new_ticks, new_marker, new_signal, new_overlay, new_binding, new_timer = _callback_bundle()
        with Registration(addon.__name__, (new_overlay, new_binding, new_timer)).opened() as enabled:
            settled(enabled)
            settled(signal.fired())
            yield from _observe(ui_pump, target_frame, notes, draws, new_ticks, new_marker, new_signal)
            assert (len(notified), len(drawn), len(ticks)) == before

    yield from verify_silent(37)
    assert bpy.ops.wm.open_mainfile(filepath=str(blend)) == {"FINISHED"}
    yield from verify_silent(41)
