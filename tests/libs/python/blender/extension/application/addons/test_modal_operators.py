"""Native tracking gesture cancellation, commit, undo, and unregistration."""

from collections.abc import Generator
from contextlib import contextmanager
from dataclasses import dataclass
from typing import Literal

import bpy
from expression import NOTHING, Ok, Option
import pytest

from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.operators.gestures import Gesture, Travel
from rasm.addons.operators.modal import Modal
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.registration.declarations import Registration
from rasm.blender_host.plugin import Extension
from rasm.blender_host.windows import Window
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
def _tracking(extension: Extension, window: Window, scene: bpy.types.Scene, initial: float, /, *, undo: bool = False, native_region: bool = False) -> Generator[_Tracking]:
    area, region = window.area()
    shown = window.native
    x = region.x + min(region.width, shown.width - region.x) // 3
    y = region.y + min(region.height, shown.height - region.y) // 3
    preferences = bpy.context.preferences
    assert preferences is not None
    threshold = int(preferences.inputs.drag_threshold * preferences.system.ui_scale)
    target = bpy.data.objects.new("Tracked Object", None)
    target.location.z = initial
    scene.collection.objects.link(target)
    held = _Tracking(shown, target.name, (x, y), threshold, [], [], [], [])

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

    @Operator.of(invoke=Modal(gesture=Gesture.TRACK, begin=begin, preview=preview, restore=restore, status=status, release=release))
    def move_witness(_call: Call) -> Outcome[OperatorResult]:
        held.applied.append(held.target.location.z)
        return Ok(Finished())

    with Registration(extension.package, (move_witness,), log=Telemetry).opened() as enabled:
        active = settled(enabled)
        native = getattr(getattr(bpy.ops, active.manifest.id), move_witness.key)
        match undo:
            case True:
                assert bpy.ops.ed.undo_push(message="Before modal commit") == {"FINISHED"}
            case False:
                pass
        held.send()
        with bpy.context.temp_override(window=shown, area=area, region=region if native_region else None):
            assert native("INVOKE_DEFAULT") == {"RUNNING_MODAL"}
        yield held


# --- [TESTS] ----------------------------------------------------------------------------


def test_modal_track_cancel_restores_and_releases(extension: Extension, window: Window, scene: bpy.types.Scene) -> None:
    """Escape rolls back a preview and releases the gesture."""
    initial = 3.0
    with _tracking(extension, window, scene, initial) as held:
        dx = held.threshold + 13
        window.until(lambda: bool(held.displayed), describe=lambda: held.displayed)
        assert held.displayed[-1] == pytest.approx(initial)

        held.send(dx, 11)
        window.until(lambda: (dx, 11) in held.previewed, describe=lambda: held.previewed)
        assert held.target.location.z == pytest.approx(initial + dx)

        held.send(dx, 11, kind="ESC")
        window.until(lambda: not held.window.modal_operators, describe=lambda: list(held.window.modal_operators))
        assert held.target.location.z == pytest.approx(initial)
        assert not held.applied
        assert held.released == [pytest.approx(initial)]


def test_modal_track_commit_undo_and_redo(extension: Extension, window: Window, scene: bpy.types.Scene) -> None:
    """Click commits the final cursor delta and produces a native undo step."""
    initial = 3.0
    with _tracking(extension, window, scene, initial, undo=True) as held:
        drag, commit = held.threshold + 37, held.threshold + 48
        window.until(lambda: bool(held.displayed), describe=lambda: held.displayed)
        held.send(drag, 7)
        window.until(lambda: (drag, 7) in held.previewed, describe=lambda: held.previewed)
        assert held.target.location.z == initial + drag

        held.send(commit, 9, kind="LEFTMOUSE")
        window.until(lambda: not held.window.modal_operators, describe=lambda: list(held.window.modal_operators))

        assert held.previewed[-1] == (commit, 9)
        assert held.target.location.z == pytest.approx(initial + commit)
        assert held.applied == [pytest.approx(initial + commit)]
        assert held.released == [pytest.approx(initial)]

        for change, expected in ((bpy.ops.ed.undo, initial), (bpy.ops.ed.redo, initial + commit)):
            area, region = window.area()
            with bpy.context.temp_override(window=window.native, area=area, region=region):
                assert change() == {"FINISHED"}
            assert held.target.location.z == pytest.approx(expected)


def test_undo_ends_a_gesture_without_restoring_into_the_data_it_brings_back(extension: Extension, window: Window, scene: bpy.types.Scene) -> None:
    """Undo during a gesture releases it at once. The object it moved is gone afterwards, so a restore or another preview would fail."""
    initial = 3.0
    with _tracking(extension, window, scene, initial, undo=True) as held:
        dx = held.threshold + 13
        held.send(dx, 11)
        window.until(lambda: (dx, 11) in held.previewed, describe=lambda: held.previewed)
        area, region = window.area()
        with bpy.context.temp_override(window=window.native, area=area, region=region):
            assert bpy.ops.ed.undo() == {"FINISHED"}
        assert held.released == [pytest.approx(initial)]

        held.send(dx + 9, 11)
        window.until(lambda: not held.window.modal_operators, describe=lambda: list(held.window.modal_operators))
        assert held.name not in bpy.data.objects
        assert not held.applied


def test_unregister_releases_the_active_modal_operator(extension: Extension, window: Window, scene: bpy.types.Scene) -> None:
    """Closing registration restores and releases a gesture in progress."""
    initial = 5.0
    with _tracking(extension, window, scene, initial, native_region=True) as held:
        dx = held.threshold + 13
        held.send(dx)
        window.until(lambda: (dx, 0) in held.previewed, describe=lambda: held.previewed)
        assert held.target.location.z == pytest.approx(initial + dx)
        assert not held.released

    window.until(lambda: not held.window.modal_operators, describe=lambda: list(held.window.modal_operators))
    assert held.target.location.z == pytest.approx(initial)
    assert held.released == [pytest.approx(initial)]
    assert not held.applied
