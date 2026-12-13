"""Native UI modal gesture tests (`Gesture.TRACK` cancel/commit/undo/redo, `Gesture.DRAG_X`, and unregister-while-modal disposal) driven through `UiPump`."""

from collections.abc import Generator
from dataclasses import dataclass
from types import ModuleType

import bpy
from expression import NOTHING, Ok, Option, Some
import pytest

from rasm.blender.commands import Answer, Call, Done, Empty, Gesture, Modal, Operator, Travel
from rasm.blender.data import Registration
from rasm.blender_host.plugin import UiPump
from rasm.records import Outcome
from rasm.testing import settled

# --- [MODELS] ---------------------------------------------------------------------------


@dataclass(slots=True)
class _ModalWitness:
    """Modal operator bundled with its recorded preview, release, apply, and status logs."""

    operator: Operator[Empty]
    previewed: list[tuple[int, int]]
    released: list[float]
    applied: list[float]
    displayed: list[float]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _drag_origin(ui_pump: UiPump) -> tuple[bpy.types.Area, bpy.types.Region, int, int, int]:
    area, region = ui_pump.area("VIEW_3D")
    window = ui_pump.window
    x = region.x + min(region.width, window.width - region.x) // 3
    y = region.y + min(region.height, window.height - region.y) // 3
    preferences = bpy.context.preferences
    assert preferences is not None
    threshold = int(preferences.inputs.drag_threshold * preferences.system.ui_scale)
    return area, region, x, y, threshold


def _modal_witness(gesture: Gesture, target_name: str) -> _ModalWitness:
    previewed: list[tuple[int, int]] = []
    released: list[float] = []
    applied: list[float] = []
    displayed: list[float] = []

    def begin(_context: bpy.types.Context, _travel: Travel) -> Outcome[float]:
        return Ok(bpy.data.objects[target_name].location.z)

    def preview(_context: bpy.types.Context, initial: float, travel: Travel) -> Outcome[Option[str]]:
        match travel.dragged:
            case True:
                bpy.data.objects[target_name].location.z = initial + travel.dx
                previewed.append((travel.dx, travel.dy))
            case False:
                pass
        return Ok(NOTHING)

    def restore(_context: bpy.types.Context, initial: float) -> Outcome[None]:
        bpy.data.objects[target_name].location.z = initial
        return Ok(None)

    def release(initial: float) -> Outcome[None]:
        released.append(initial)
        return Ok(None)

    def status(layout: bpy.types.UILayout, initial: float) -> None:
        layout.label(text=f"Start at {initial:g}")
        displayed.append(initial)

    @Operator.of(Empty, invoke=Some(Modal(gesture=gesture, begin=begin, preview=preview, restore=restore, status=Some(status), release=Some(release))))
    def move_witness(_call: Call[Empty]) -> Outcome[Answer]:
        applied.append(bpy.data.objects[target_name].location.z)
        return Ok(Done())

    return _ModalWitness(operator=move_witness, previewed=previewed, released=released, applied=applied, displayed=displayed)


@pytest.mark.blender_ui
def test_modal_track_cancel_restores_and_releases(addon: ModuleType, ui_pump: UiPump, scene: bpy.types.Scene) -> Generator[float]:
    """`Gesture.TRACK` drag preview followed by `ESC` restores original `location.z`, skips commit, and runs `release`."""
    area, _, x, y, threshold = _drag_origin(ui_pump)
    cancel_dx = threshold + 13
    target = bpy.data.objects.new("ModalCancelCube", None)
    target.location.z = 3.0
    scene.collection.objects.link(target)
    witness = _modal_witness(Gesture.TRACK, target.name)

    with Registration(addon.__name__, (witness.operator,)).opened() as enabled:
        active = settled(enabled)
        native = getattr(getattr(bpy.ops, active.manifest.id), witness.operator.key)
        ui_pump.window.event_simulate(type="MOUSEMOVE", value="NOTHING", x=x, y=y)
        with bpy.context.temp_override(window=ui_pump.window, area=area):
            assert native("INVOKE_DEFAULT") == {"RUNNING_MODAL"}
        yield from ui_pump.until(lambda: bool(witness.displayed), describe=lambda: (list(ui_pump.window.modal_operators), witness.displayed))
        assert witness.displayed[-1] == pytest.approx(3.0)

        ui_pump.window.event_simulate(type="MOUSEMOVE", value="NOTHING", x=x + cancel_dx, y=y + 11)
        yield from ui_pump.until(lambda: (cancel_dx, 11) in witness.previewed, describe=lambda: witness.previewed)
        assert target.location.z == pytest.approx(3.0 + cancel_dx)

        ui_pump.window.event_simulate(type="ESC", value="PRESS", x=x + cancel_dx, y=y + 11)
        yield from ui_pump.until(lambda: not ui_pump.window.modal_operators, describe=lambda: list(ui_pump.window.modal_operators))
        assert target.location.z == pytest.approx(3.0)
        assert not witness.applied
        assert witness.released == [pytest.approx(3.0)]


@pytest.mark.blender_ui
def test_modal_track_commit_undo_and_redo(addon: ModuleType, ui_pump: UiPump, scene: bpy.types.Scene) -> Generator[float]:
    """`Gesture.TRACK` drag + `LEFTMOUSE` commit applies previewed value, pushes undo, and round-trips through `ed.undo()` and `ed.redo()`."""
    area, region, x, y, threshold = _drag_origin(ui_pump)
    drag_dx, apply_dx = threshold + 37, threshold + 48
    target = bpy.data.objects.new("ModalCommitCube", None)
    target.location.z = 3.0
    scene.collection.objects.link(target)
    witness = _modal_witness(Gesture.TRACK, target.name)

    with Registration(addon.__name__, (witness.operator,)).opened() as enabled:
        active = settled(enabled)
        native = getattr(getattr(bpy.ops, active.manifest.id), witness.operator.key)
        assert bpy.ops.ed.undo_push(message="Before modal commit") == {"FINISHED"}

        ui_pump.window.event_simulate(type="MOUSEMOVE", value="NOTHING", x=x, y=y)
        with bpy.context.temp_override(window=ui_pump.window, area=area):
            assert native("INVOKE_DEFAULT") == {"RUNNING_MODAL"}
        yield from ui_pump.until(lambda: bool(witness.displayed), describe=lambda: witness.displayed)

        ui_pump.window.event_simulate(type="MOUSEMOVE", value="NOTHING", x=x + drag_dx, y=y + 7)
        ui_pump.window.event_simulate(type="LEFTMOUSE", value="PRESS", x=x + apply_dx, y=y + 9)
        yield from ui_pump.until(lambda: not ui_pump.window.modal_operators, describe=lambda: list(ui_pump.window.modal_operators))

        assert (drag_dx, 7) in witness.previewed
        assert witness.previewed[-1] == (apply_dx, 9)
        assert bpy.data.objects["ModalCommitCube"].location.z == pytest.approx(3.0 + apply_dx)
        assert witness.applied == [pytest.approx(3.0 + apply_dx)]
        assert witness.released == [pytest.approx(3.0)]

        with bpy.context.temp_override(window=ui_pump.window, area=area, region=region):
            assert bpy.ops.ed.undo() == {"FINISHED"}
        assert bpy.data.objects["ModalCommitCube"].location.z == pytest.approx(3.0)
        with bpy.context.temp_override(window=ui_pump.window, area=area, region=region):
            assert bpy.ops.ed.redo() == {"FINISHED"}
        assert bpy.data.objects["ModalCommitCube"].location.z == pytest.approx(3.0 + apply_dx)


@pytest.mark.blender_ui
def test_modal_drag_x_and_unregister_while_modal_disposes(addon: ModuleType, ui_pump: UiPump, scene: bpy.types.Scene) -> Generator[float]:
    """`Gesture.DRAG_X` commits on button release and closing `Registration` while a modal operator is running invokes `release` cleanly."""
    area, _, x, y, threshold = _drag_origin(ui_pump)
    dx = threshold + 25
    target = bpy.data.objects.new("ModalDragXCube", None)
    target.location.z = 5.0
    scene.collection.objects.link(target)
    witness = _modal_witness(Gesture.DRAG_X, target.name)

    with Registration(addon.__name__, (witness.operator,)).opened() as enabled:
        active = settled(enabled)
        native = getattr(getattr(bpy.ops, active.manifest.id), witness.operator.key)
        ui_pump.window.event_simulate(type="MOUSEMOVE", value="NOTHING", x=x, y=y)
        with bpy.context.temp_override(window=ui_pump.window, area=area):
            assert native("INVOKE_DEFAULT") == {"RUNNING_MODAL"}
        yield from ui_pump.until(lambda: bool(witness.displayed), describe=lambda: witness.displayed)

        ui_pump.window.event_simulate(type="MOUSEMOVE", value="NOTHING", x=x + dx, y=y + 5)
        ui_pump.window.event_simulate(type="LEFTMOUSE", value="RELEASE", x=x + dx, y=y + 5)
        yield from ui_pump.until(lambda: not ui_pump.window.modal_operators, describe=lambda: list(ui_pump.window.modal_operators))
        assert witness.applied == [pytest.approx(5.0 + dx)]
        assert witness.released == [pytest.approx(5.0)]

        displayed_before = len(witness.displayed)
        ui_pump.window.event_simulate(type="MOUSEMOVE", value="NOTHING", x=x, y=y)
        with bpy.context.temp_override(window=ui_pump.window, area=area):
            assert native("INVOKE_DEFAULT") == {"RUNNING_MODAL"}
        yield from ui_pump.until(lambda: len(witness.displayed) > displayed_before, describe=lambda: witness.displayed)

    assert len(witness.released) == 2
