"""Native UI callback lifetimes (`Subscription`, `Timer`, `Overlay` + `Signal`) across `.blend` reload, `ed.undo()`, and silence after `unregister()`, plus live clipboard `Snapshot.copied`/`pasted`."""

from collections.abc import Generator
from contextlib import ExitStack
from pathlib import Path
from types import ModuleType

import bpy
from expression import Ok, Option, Some
import pytest

from rasm.blender.data import Registration, Snapshot, Subscription, Timer
from rasm.blender.ui import AreaQuery, Canvas, Drawing, DrawingPart, Metrics, Overlay, Rect, Signal
from rasm.blender_host.plugin import UiPump
from rasm.records import Outcome, Reason
from rasm.testing import refused, settled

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
def test_callbacks_survive_file_reload(addon: ModuleType, ui_pump: UiPump, tmp_path: Path) -> Generator[float]:
    """`Subscription`, `Timer`, and `Overlay` + `Signal` fire before and after `.blend` save and reopen."""
    notified, drawn, ticks, marker, signal, overlay, binding, timer = _callback_bundle()
    blend = tmp_path / "callback_reload.blend"

    with Registration(addon.__name__, (overlay, binding, timer)).opened() as enabled:
        settled(enabled)
        yield from _observe(ui_pump, 17, notified, drawn, ticks, marker, signal)
        assert bpy.ops.wm.save_as_mainfile(filepath=str(blend)) == {"FINISHED"}
        _set_frame(19)
        assert bpy.ops.wm.open_mainfile(filepath=str(blend)) == {"FINISHED"}
        assert _frame() == 17
        yield from _observe(ui_pump, 23, notified, drawn, ticks, marker, signal)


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
    setting = bpy.types.Scene.bl_rna.properties["frame_current"]
    area, _ = ui_pump.area("VIEW_3D")

    def verify_silent(target_frame: int) -> Generator[float]:
        witness_notes: list[int] = []
        witness_draws: list[int] = []

        def record_note() -> Outcome[None]:
            witness_notes.append(_frame())
            return Ok(None)

        witness = Subscription(owner=bpy.types.Scene, setting=setting, body=record_note)
        with Registration(addon.__name__, (witness,)).opened() as active:
            settled(active)
            watch = bpy.types.SpaceView3D.draw_handler_add(lambda: witness_draws.append(_frame()), (), "WINDOW", "POST_PIXEL")
            with ExitStack() as cleanup:
                cleanup.callback(bpy.types.SpaceView3D.draw_handler_remove, watch, "WINDOW")
                _set_frame(target_frame)
                area.tag_redraw()
                yield from ui_pump.until(lambda: target_frame in witness_notes and target_frame in witness_draws, describe=lambda: (witness_notes, witness_draws))
                assert (len(notified), len(drawn), len(ticks)) == before

    yield from verify_silent(37)
    assert bpy.ops.wm.open_mainfile(filepath=str(blend)) == {"FINISHED"}
    yield from verify_silent(41)


@pytest.mark.blender_ui
def test_snapshot_copied_and_pasted_roundtrip_via_live_clipboard() -> None:
    """In UI mode, `Snapshot.copied` writes valid JSON to `window_manager.clipboard`, `Snapshot.pasted` applies to matching RNA struct types, and refuses mismatched types."""
    assert bpy.context.window_manager is not None
    src = bpy.data.lights.new("ClipSrc", "AREA")
    assert isinstance(src, bpy.types.AreaLight)
    src.energy = 123.5
    dst = bpy.data.lights.new("ClipDst", "AREA")
    assert isinstance(dst, bpy.types.AreaLight)
    dst.energy = 10.0
    wrong = bpy.data.lights.new("ClipWrong", "POINT")

    snap = settled(Snapshot.capture(src))
    snap.copied(bpy.context.window_manager)
    assert bpy.context.window_manager.clipboard
    results = settled(Snapshot.pasted(bpy.context.window_manager, (dst,)))
    assert len(results) == 1
    assert dst.energy == pytest.approx(123.5)
    refused(Snapshot.pasted(bpy.context.window_manager, (wrong,)), Reason.OUTSIDE)
