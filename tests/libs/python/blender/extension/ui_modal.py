"""Native pointer events exercise cancellation, commit and Blender undo."""

from collections.abc import Generator
from pathlib import Path
from time import monotonic
from types import ModuleType

import bpy
from expression import NOTHING, Ok, Option, Some

from rasm.extension.commands import Answer, Call, Done, Empty, Gesture, Modal, Operator, Travel
from rasm.extension.data import Registration
from rasm.records import Outcome

# --- [OPERATIONS] ------------------------------------------------------------------------


def run(addon: ModuleType, _artifacts: Path) -> Generator[float]:
    """Roll back an actual drag, then apply another and undo its committed result."""
    manager = bpy.context.window_manager
    assert manager is not None
    window = manager.windows[0]
    area = next(area for area in window.screen.areas if area.type == "VIEW_3D")
    region = next(region for region in area.regions if region.type == "WINDOW")
    x = region.x + min(region.width, window.width - region.x) // 3
    y = region.y + min(region.height, window.height - region.y) // 3
    preferences = bpy.context.preferences
    assert preferences is not None
    threshold = int(preferences.inputs.drag_threshold * preferences.system.ui_scale)
    cancel_dx, drag_dx, apply_dx = threshold + 13, threshold + 37, threshold + 48
    target = bpy.data.objects["Cube"]
    target.location.z = 3.0
    previewed: list[tuple[int, int]] = []
    released: list[float] = []
    applied: list[float] = []
    displayed: list[float] = []

    def begin(_context: bpy.types.Context, _travel: Travel) -> Outcome[float]:
        """Copy the location needed for cancellation."""
        return Ok(target.location.z)

    def preview(_context: bpy.types.Context, initial: float, travel: Travel) -> Outcome[Option[str]]:
        """Write real temporary scene data from the native pointer displacement."""
        if travel.dragged:
            target.location.z = initial + travel.dx
            previewed.append((travel.dx, travel.dy))
        return Ok(NOTHING)

    def restore(_context: bpy.types.Context, initial: float) -> Outcome[None]:
        """Restore location from the gesture start."""
        target.location.z = initial
        return Ok(None)

    def release(initial: float) -> Outcome[None]:
        """Record disposal of the gesture's state."""
        released.append(initial)
        return Ok(None)

    def status(layout: bpy.types.UILayout, initial: float) -> None:
        """Draw the status text in the host header and record the drawn value."""
        layout.label(text=f"Start at {initial:g}")
        displayed.append(initial)

    @Operator.of(Empty, invoke=Some(Modal(gesture=Gesture.TRACK, begin=begin, preview=preview, restore=restore, status=Some(status), release=Some(release))))
    def move_witness(_call: Call[Empty]) -> Outcome[Answer]:
        """Commit the previewed location."""
        applied.append(target.location.z)
        return Ok(Done())

    with Registration(addon.__name__, (move_witness,)).opened() as enabled:
        assert isinstance(enabled, Ok), enabled
        native = getattr(getattr(bpy.ops, enabled.ok.manifest.id), move_witness.key)
        assert bpy.ops.ed.undo_push(message="Before modal change") == {"FINISHED"}

        def invoked() -> Generator[float]:
            known = len(displayed)
            window.event_simulate(type="MOUSEMOVE", value="NOTHING", x=x, y=y)
            with bpy.context.temp_override(window=window, area=area):
                assert native("INVOKE_DEFAULT") == {"RUNNING_MODAL"}
            deadline = monotonic() + 5.0
            while len(displayed) == known:
                assert monotonic() < deadline, (list(window.modal_operators), displayed)
                yield 0.0
            assert displayed[-1] == 3.0

        yield from invoked()
        window.event_simulate(type="MOUSEMOVE", value="NOTHING", x=x + cancel_dx, y=y + 11)
        deadline = monotonic() + 3.0
        while (cancel_dx, 11) not in previewed:
            assert monotonic() < deadline, previewed
            yield 0.0
        assert target.location.z == 3.0 + cancel_dx

        window.event_simulate(type="ESC", value="PRESS", x=x + cancel_dx, y=y + 11)
        deadline = monotonic() + 3.0
        while window.modal_operators:
            assert monotonic() < deadline
            yield 0.0
        assert target.location.z == 3.0
        assert not applied
        assert released == [3.0]

        yield from invoked()
        window.event_simulate(type="MOUSEMOVE", value="NOTHING", x=x + drag_dx, y=y + 7)
        window.event_simulate(type="LEFTMOUSE", value="PRESS", x=x + apply_dx, y=y + 9)
        deadline = monotonic() + 3.0
        while window.modal_operators:
            assert monotonic() < deadline
            yield 0.0
        assert (drag_dx, 7) in previewed
        assert previewed[-1] == (apply_dx, 9)
        assert target.location.z == 3.0 + apply_dx
        assert applied == [3.0 + apply_dx]
        assert released == [3.0, 3.0]

        with bpy.context.temp_override(window=window, area=area, region=region):
            assert bpy.ops.ed.undo() == {"FINISHED"}
        assert bpy.data.objects["Cube"].location.z == 3.0
        with bpy.context.temp_override(window=window, area=area, region=region):
            assert bpy.ops.ed.redo() == {"FINISHED"}
        assert bpy.data.objects["Cube"].location.z == 3.0 + apply_dx
