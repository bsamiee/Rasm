"""Native tracking gesture cancellation, commit, undo, and unregistration."""

from collections.abc import Generator
from contextlib import contextmanager
from dataclasses import dataclass
from types import ModuleType
from typing import Literal

import bpy
from expression import NOTHING, Ok, Option, Some
import pytest

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Answer, Done
from rasm.addons.input.gestures import Gesture, Travel
from rasm.addons.input.modal import Modal
from rasm.addons.registration.declarations import Registration
from rasm.blender_host.events import UiPump
from rasm.records.faults import Outcome
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


@dataclass(slots=True)
class _Tracking:
    window: bpy.types.Window
    name: str
    origin: tuple[int, int]
    threshold: int
    previewed: list[tuple[int, int]]
    released: list[float]
    applied: list[float]
    displayed: list[float]

    @property
    def target(self) -> bpy.types.Object:
        return bpy.data.objects[self.name]

    def send(self, dx: int = 0, dy: int = 0, /, *, kind: Literal["MOUSEMOVE", "ESC", "LEFTMOUSE"] = "MOUSEMOVE") -> None:
        x, y = self.origin
        self.window.event_simulate(type=kind, value="NOTHING" if kind == "MOUSEMOVE" else "PRESS", x=x + dx, y=y + dy)


@contextmanager
def _tracking(addon: ModuleType, ui_pump: UiPump, scene: bpy.types.Scene, initial: float, /, *, undo: bool = False, native_region: bool = False) -> Generator[_Tracking]:
    area, region = ui_pump.area()
    window = ui_pump.window
    x = region.x + min(region.width, window.width - region.x) // 3
    y = region.y + min(region.height, window.height - region.y) // 3
    preferences = bpy.context.preferences
    assert preferences is not None
    threshold = int(preferences.inputs.drag_threshold * preferences.system.ui_scale)
    target = bpy.data.objects.new("Tracked Object", None)
    target.location.z = initial
    scene.collection.objects.link(target)
    held = _Tracking(window, target.name, (x, y), threshold, [], [], [], [])

    def begin(_context: bpy.types.Context, _travel: Travel) -> Outcome[float]:
        return Ok(held.target.location.z)

    def preview(_context: bpy.types.Context, start: float, travel: Travel) -> Outcome[Option[str]]:
        match travel.dragged:
            case True:
                held.target.location.z = start + travel.dx
                held.previewed.append((travel.dx, travel.dy))
            case False:
                pass
        return Ok(NOTHING)

    def restore(_context: bpy.types.Context, start: float) -> Outcome[None]:
        held.target.location.z = start
        return Ok(None)

    def release(start: float) -> Outcome[None]:
        held.released.append(start)
        return Ok(None)

    def status(layout: bpy.types.UILayout, start: float) -> None:
        layout.label(text=f"Start at {start:g}")
        held.displayed.append(start)

    @Operator.of(Empty, invoke=Some(Modal(gesture=Gesture.TRACK, begin=begin, preview=preview, restore=restore, status=Some(status), release=Some(release))))
    def move_witness(_call: Call[Empty]) -> Outcome[Answer]:
        held.applied.append(held.target.location.z)
        return Ok(Done())

    with Registration(addon.__name__, (move_witness,)).opened() as enabled:
        active = settled(enabled)
        native = getattr(getattr(bpy.ops, active.manifest.id), move_witness.key)
        match undo:
            case True:
                assert bpy.ops.ed.undo_push(message="Before modal commit") == {"FINISHED"}
            case False:
                pass
        held.send()
        with bpy.context.temp_override(window=window, area=area, region=region if native_region else None):
            assert native("INVOKE_DEFAULT") == {"RUNNING_MODAL"}
        yield held


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.blender_ui
def test_modal_track_cancel_restores_and_releases(addon: ModuleType, ui_pump: UiPump, scene: bpy.types.Scene) -> Generator[float]:
    """Escape rolls back a preview and releases the gesture."""
    initial = 3.0
    with _tracking(addon, ui_pump, scene, initial) as held:
        dx = held.threshold + 13
        yield from ui_pump.until(lambda: bool(held.displayed), describe=lambda: held.displayed)
        assert held.displayed[-1] == pytest.approx(initial)

        held.send(dx, 11)
        yield from ui_pump.until(lambda: (dx, 11) in held.previewed, describe=lambda: held.previewed)
        assert held.target.location.z == pytest.approx(initial + dx)

        held.send(dx, 11, kind="ESC")
        yield from ui_pump.until(lambda: not held.window.modal_operators, describe=lambda: list(held.window.modal_operators))
        assert held.target.location.z == pytest.approx(initial)
        assert not held.applied
        assert held.released == [pytest.approx(initial)]


@pytest.mark.blender_ui
def test_modal_track_commit_undo_and_redo(addon: ModuleType, ui_pump: UiPump, scene: bpy.types.Scene) -> Generator[float]:
    """Click commits the final cursor delta and produces a native undo step."""
    yield from ui_pump.step()
    initial = 3.0
    with _tracking(addon, ui_pump, scene, initial, undo=True) as held:
        drag, commit = held.threshold + 37, held.threshold + 48
        yield from ui_pump.until(lambda: bool(held.displayed), describe=lambda: held.displayed)
        held.send(drag, 7)
        yield from ui_pump.until(lambda: (drag, 7) in held.previewed, describe=lambda: held.previewed)
        assert held.target.location.z == initial + drag

        held.send(commit, 9, kind="LEFTMOUSE")
        yield from ui_pump.until(lambda: not held.window.modal_operators, describe=lambda: list(held.window.modal_operators))

        assert held.previewed[-1] == (commit, 9)
        assert held.target.location.z == pytest.approx(initial + commit)
        assert held.applied == [pytest.approx(initial + commit)]
        assert held.released == [pytest.approx(initial)]

        for change, expected in ((bpy.ops.ed.undo, initial), (bpy.ops.ed.redo, initial + commit)):
            area, region = ui_pump.area()
            with bpy.context.temp_override(window=ui_pump.window, area=area, region=region):
                assert change() == {"FINISHED"}
            assert held.target.location.z == pytest.approx(expected)


@pytest.mark.blender_ui
def test_unregister_releases_the_active_modal_operator(addon: ModuleType, ui_pump: UiPump, scene: bpy.types.Scene) -> Generator[float]:
    """Closing registration restores and releases a gesture in progress."""
    initial = 5.0
    with _tracking(addon, ui_pump, scene, initial, native_region=True) as held:
        dx = held.threshold + 13
        held.send(dx)
        yield from ui_pump.until(lambda: (dx, 0) in held.previewed, describe=lambda: held.previewed)
        assert held.target.location.z == pytest.approx(initial + dx)
        assert not held.released

    yield from ui_pump.until(lambda: not held.window.modal_operators, describe=lambda: list(held.window.modal_operators))
    assert held.target.location.z == pytest.approx(initial)
    assert held.released == [pytest.approx(initial)]
    assert not held.applied
