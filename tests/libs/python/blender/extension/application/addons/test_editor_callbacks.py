"""Native UI callback lifetimes across file reload, undo, and unregistration."""

from collections.abc import Callable, Generator
from contextlib import contextmanager

import bpy
from expression import NOTHING, Ok, Option, Some
import pytest

from rasm.addons.drawing.canvas import Canvas
from rasm.addons.drawing.overlays import Overlay, RedrawSignal
from rasm.addons.lifecycle.callbacks import Subscription, Timer
from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.registration.declarations import Registration
from rasm.addons.screens.areas import AreaQuery
from rasm.addons.theme import Metrics
from rasm.blender_host.plugin import BlendFile, Extension
from rasm.blender_host.windows import Window
from rasm.datablocks.evaluation.updates import publish_rna
from rasm.datablocks.rna.conditions import Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.records.faults import Outcome
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


def _active_scene() -> bpy.types.Scene:
    scene = bpy.context.scene
    assert scene is not None
    return scene


@contextmanager
def _watching(extension: Extension, window: Window, /) -> Generator[tuple[Callable[[int], None], RedrawSignal, Callable[[], tuple[int, int, int]]]]:
    notified: list[int] = []
    drawn: list[tuple[int, int]] = []
    ticks: list[int] = []
    revision = 0

    def changed() -> Outcome[None]:
        notified.append(_active_scene().frame_current)
        return Ok(None)

    def tick() -> Outcome[float | None]:
        ticks.append(_active_scene().frame_current)
        return Ok(0.0)

    def read(_metrics: Metrics) -> Outcome[Option[tuple[int, int]]]:
        return Ok(Some((_active_scene().frame_current, revision)))

    def paint(value: tuple[int, int], _canvas: Canvas) -> None:
        drawn.append(value)

    query = AreaQuery(space=bpy.types.SpaceView3D)
    setting = bpy.types.Scene.bl_rna.properties["frame_current"]
    binding = Subscription(bpy.types.Scene, (setting.identifier,), changed)
    signal = RedrawSignal()
    overlay = Overlay(area=query, read=read, draw=paint, triggers=((bpy.types.Scene, setting.identifier), signal), respect_overlays=False)

    def observe(value: int) -> None:
        nonlocal revision
        _active_scene().frame_current = value
        window.until(lambda: value in notified and (value, revision) in drawn and ticks.count(value) >= 2, describe=lambda: (notified, drawn, ticks[-5:]))
        revision += 1
        expected = (value, revision)
        assert expected not in drawn
        settled(signal.fired())
        window.until(lambda: expected in drawn, describe=lambda: drawn)

    with Registration(extension.package, (overlay, binding, Timer(tick)), log=Telemetry).opened() as enabled:
        settled(enabled)
        yield observe, signal, lambda: (len(notified), len(drawn), len(ticks))


# --- [TESTS] ----------------------------------------------------------------------------


def test_callbacks_survive_file_reload(extension: Extension, window: Window, blend_file: BlendFile) -> None:
    """`Subscription`, `Timer`, and `Overlay` + `Signal` fire before and after `.blend` save and reopen."""
    with _watching(extension, window) as (observe, _, counts):
        observe(17)
        before = counts()[0]
        publish_rna((bpy.types.Scene, "frame_current"))
        window.until(lambda: counts()[0] > before, describe=counts)
        blend_file.save()
        _active_scene().frame_current = 19
        assert blend_file.open().frame_current == 17
        observe(23)


def test_drawing_under_the_pointer_survives_file_reload(extension: Extension, window: Window, blend_file: BlendFile) -> None:
    """A drawing under the pointer is drawn again in the window of a reopened file."""
    drawn: list[bool] = []
    overlay = Overlay(area=AreaQuery(space=bpy.types.SpaceView3D), read=lambda _metrics: Ok(Some(True)), draw=lambda state, _canvas: drawn.append(state), respect_overlays=False, cursor="VIEW_3D")

    def pointed() -> None:
        drawn.clear()
        _, region = window.area()
        window.native.event_simulate(type="MOUSEMOVE", value="NOTHING", x=region.x + region.width // 2, y=region.y + region.height // 2)
        window.until(lambda: bool(drawn))

    with Registration(extension.package, (overlay,), log=Telemetry).opened() as enabled:
        settled(enabled)
        pointed()
        blend_file.reload()
        window.step()
        pointed()


def test_drawing_is_erased_once_its_condition_ends(extension: Extension, window: Window, scene: bpy.types.Scene) -> None:
    """A trigger redraws the editor although the condition of its drawing no longer holds."""
    drawn: list[bool] = []
    redrawn: list[bool] = []
    signal = RedrawSignal()

    def seen(_metrics: Metrics) -> Outcome[Option[bool]]:
        redrawn.append(True)
        return Ok(NOTHING)

    watcher = Overlay(area=AreaQuery(space=bpy.types.SpaceView3D), read=seen, draw=lambda _state, _canvas: None, respect_overlays=False)
    query = AreaQuery(space=bpy.types.SpaceView3D, shows=Equals(descriptor=Descriptor.of(bpy.types.Scene, "use_gravity", bpy.types.BoolProperty)))
    overlay = Overlay(area=query, read=lambda _metrics: Ok(Some(True)), draw=lambda state, _canvas: drawn.append(state), triggers=(signal,), respect_overlays=False)

    with Registration(extension.package, (watcher, overlay), log=Telemetry).opened() as enabled:
        settled(enabled)
        settled(signal.fired())
        window.until(lambda: bool(drawn))
        scene.use_gravity = False
        window.step(0.1)
        window.step(0.1)
        drawn.clear()
        redrawn.clear()
        settled(signal.fired())
        window.until(lambda: bool(redrawn))
        assert not drawn


def test_callbacks_survive_undo(extension: Extension, window: Window, scene: bpy.types.Scene) -> None:
    """`Subscription`, `Timer`, and `Overlay` remain live after `ed.undo_push()` and `ed.undo()`."""
    obj = bpy.data.objects.new("UndoProbe", None)
    obj.location.z = 2.0
    scene.collection.objects.link(obj)
    name = obj.name

    with _watching(extension, window) as (observe, _, _):
        observe(11)
        assert bpy.ops.ed.undo_push(message="Before move") == {"FINISHED"}
        obj.location.z = 13.0
        assert bpy.ops.ed.undo_push(message="After move") == {"FINISHED"}
        assert bpy.ops.ed.undo() == {"FINISHED"}
        assert bpy.data.objects[name].location.z == pytest.approx(2.0)
        observe(29)


def test_callbacks_silent_after_unregister(extension: Extension, window: Window, blend_file: BlendFile) -> None:
    """Closing `Registration` silences `Subscription`, `Timer`, and `Overlay` both immediately and after `.blend` reload."""
    with _watching(extension, window) as (observe, signal, counts):
        observe(7)
        blend_file.save()

    before = counts()

    def verify_silent(target_frame: int) -> None:
        with _watching(extension, window) as (observe, _, _):
            settled(signal.fired())
            observe(target_frame)
            assert counts() == before

    verify_silent(37)
    blend_file.open()
    verify_silent(41)
