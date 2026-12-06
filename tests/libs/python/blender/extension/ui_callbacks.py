"""Native loop callbacks resume after a file load and stop when their registration closes."""

from collections.abc import Generator
from pathlib import Path
from time import monotonic
from types import ModuleType

import bpy
from expression import Ok, Option, Some

from rasm.extension.data import Registration, Subscription, Timer
from rasm.extension.ui import AreaQuery, Canvas, Drawing, DrawingPart, Metrics, Overlay, Rect, Signal
from rasm.records import Outcome

# --- [OPERATIONS] ------------------------------------------------------------------------


def run(addon: ModuleType, artifacts: Path) -> Generator[float]:
    """Exercise native subscription, continuing timer and GPU drawing lifetimes together."""
    notified: list[int] = []
    drawn: list[tuple[int, int]] = []
    ticks: list[int] = []
    marker = 0

    def frame() -> int:
        """Read the live scene, including after its previous RNA references expire."""
        assert bpy.context.scene is not None
        return bpy.context.scene.frame_current

    def changed() -> Outcome[None]:
        """Acknowledge a message bus event with its current native value."""
        notified.append(frame())
        return Ok(None)

    def tick() -> Outcome[Option[float]]:
        """Run on consecutive host timer passes until registration closes."""
        ticks.append(frame())
        return Ok(Some(0.0))

    def read(_metrics: Metrics) -> Outcome[Option[tuple[int, int]]]:
        """The overlay reads from the loaded scene in each draw."""
        return Ok(Some((frame(), marker)))

    def paint(value: tuple[int, int], canvas: Canvas) -> None:
        """Paint a marker in the actual viewport before recording the observed frame."""
        canvas.frame(Rect(x=12, y=16, width=28, height=20), (0.1, 0.4, 0.8, 1.0), (0.8, 0.4, 0.1, 1.0), radius=3.0)
        drawn.append(value)

    query = AreaQuery(space=bpy.types.SpaceView3D)
    setting = bpy.types.Scene.bl_rna.properties["frame_current"]
    refresh = (bpy.types.Scene, setting.identifier)
    binding = Subscription(owner=bpy.types.Scene, setting=setting, body=changed)
    signal = Signal()
    overlay = Overlay(drawing=Drawing(area=query, part=DrawingPart(read=read, drawn=paint), refreshes=(refresh, signal)), respect_overlays=False)
    path = artifacts / "callback_scene.blend"

    def set_frame(value: int) -> None:
        """Send the event through Blender's data API."""
        assert bpy.context.scene is not None
        bpy.context.scene.frame_current = value

    def observed(value: int) -> Generator[float]:
        """Observe native callbacks, then request a redraw without changing Blender data."""
        nonlocal marker
        set_frame(value)
        deadline = monotonic() + 5.0
        while value not in notified or (value, marker) not in drawn or ticks.count(value) < 2:
            assert monotonic() < deadline, (notified, drawn, ticks[-5:])
            yield 0.0
        marker += 1
        assert isinstance(signal.fired(), Ok)
        while (value, marker) not in drawn:
            assert monotonic() < deadline, drawn
            yield 0.0

    def silent(value: int, before: tuple[int, int, int]) -> Generator[float]:
        """Require fresh native events to leave every closed callback silent."""
        native_notifications: list[int] = []
        native_draws: list[int] = []

        def witnessed() -> Outcome[None]:
            native_notifications.append(frame())
            return Ok(None)

        witness = Subscription(owner=bpy.types.Scene, setting=setting, body=witnessed)
        with Registration(addon.__name__, (witness,)).opened() as enabled:
            assert isinstance(enabled, Ok), enabled
            watch = bpy.types.SpaceView3D.draw_handler_add(lambda: native_draws.append(frame()), (), "WINDOW", "POST_PIXEL")
            try:
                set_frame(value)
                manager = bpy.context.window_manager
                assert manager is not None
                located = query.first(manager.windows)
                assert isinstance(located, Ok), located
                located.ok.area.tag_redraw()
                deadline = monotonic() + 5.0
                while value not in native_notifications or value not in native_draws:
                    assert monotonic() < deadline, (native_notifications, native_draws)
                    yield 0.0
                assert (len(notified), len(drawn), len(ticks)) == before
            finally:
                bpy.types.SpaceView3D.draw_handler_remove(watch, "WINDOW")

    with Registration(addon.__name__, (overlay, binding, Timer(body=tick))).opened() as enabled:
        assert isinstance(enabled, Ok), enabled
        yield from observed(17)
        assert bpy.ops.wm.save_as_mainfile(filepath=str(path)) == {"FINISHED"}
        set_frame(19)
        assert bpy.ops.wm.open_mainfile(filepath=str(path)) == {"FINISHED"}
        assert frame() == 17
        yield from observed(23)

        original = bpy.data.objects["Cube"].location.z
        assert bpy.ops.ed.undo_push(message="Before changing location") == {"FINISHED"}
        bpy.data.objects["Cube"].location.z = original + 11.0
        assert bpy.ops.ed.undo_push(message="Changed location") == {"FINISHED"}
        assert bpy.ops.ed.undo() == {"FINISHED"}
        assert bpy.data.objects["Cube"].location.z == original
        yield from observed(29)

    before = len(notified), len(drawn), len(ticks)
    yield from silent(37, before)
    assert bpy.ops.wm.open_mainfile(filepath=str(path)) == {"FINISHED"}
    yield from silent(41, before)
