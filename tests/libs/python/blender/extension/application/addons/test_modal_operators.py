"""Each way a gesture that moves an object can end."""

from collections.abc import Callable, Generator
from contextlib import contextmanager
from dataclasses import dataclass, field
from typing import Final, TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option

from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.operators.gestures import Gesture, Travel
from rasm.addons.operators.modal import Modal
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.registration.declarations import Registration
from rasm.blender_host.plugin import Extension
from rasm.blender_host.windows import Window
from rasm.datablocks.operators import call_operator
from rasm.records.faults import Outcome
from rasm.testing.outcomes import settled

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

START: Final = 3.0

# --- [FIXTURES] -------------------------------------------------------------------------


@dataclass(slots=True, kw_only=True)
class _Tracking:
    """An object a gesture raises by the pointer's travel in pixels, and what the gesture called on the way."""

    window: Window
    name: str
    origin: tuple[int, int]
    travel: int
    previewed: list[int] = field(default_factory=list)
    displayed: list[float] = field(default_factory=list)
    applied: list[float] = field(default_factory=list)
    released: list[float] = field(default_factory=list)

    @property
    def target(self) -> bpy.types.Object:
        return bpy.data.objects[self.name]

    def send(self, kind: "rna_enums.EventTypeItems", dx: int) -> None:
        x, y = self.origin
        self.window.native.event_simulate(type=kind, value="NOTHING" if kind == "MOUSEMOVE" else "PRESS", x=x + dx, y=y)

    def drag(self) -> None:
        """Moves the pointer past the drag threshold and waits for the preview."""
        self.send("MOUSEMOVE", self.travel)
        self.window.until(lambda: self.travel in self.previewed, describe=lambda: self.previewed)
        assert self.target.location.z == START + self.travel

    def wait_for_end(self) -> None:
        self.window.until(lambda: not self.window.native.modal_operators, describe=lambda: list(self.window.native.modal_operators))

    def step_history(self, change: Callable[[], object]) -> None:
        area, region = self.window.area()
        with bpy.context.temp_override(window=self.window.native, area=area, region=region):
            assert change() == {"FINISHED"}


@contextmanager
def _tracking(extension: Extension, window: Window, scene: bpy.types.Scene) -> Generator[_Tracking]:
    area, region = window.area()
    preferences = bpy.context.preferences
    assert preferences is not None
    target = bpy.data.objects.new("Tracked", None)
    target.location.z = START
    scene.collection.objects.link(target)
    held = _Tracking(
        window=window, name=target.name, origin=(region.x + region.width // 2, region.y + region.height // 2), travel=int(preferences.inputs.drag_threshold * preferences.system.ui_scale) + 13
    )

    def preview(_context: bpy.types.Context, start: float, travel: Travel) -> Outcome[Option[str]]:
        if travel.dragged:
            held.target.location.z = start + travel.dx
            held.previewed.append(travel.dx)
        return Ok(NOTHING)

    def restore(_context: bpy.types.Context, start: float) -> Outcome[None]:
        held.target.location.z = start
        return Ok(None)

    def release(start: float) -> Outcome[None]:
        held.released.append(start)
        return Ok(None)

    gesture = Modal[float](
        gesture=Gesture.TRACK, begin=lambda _context, _travel: Ok(held.target.location.z), preview=preview, restore=restore, status=lambda _layout, start: held.displayed.append(start), release=release
    )

    @Operator.of(invoke=gesture)
    def raise_object(_call: Call) -> None:
        held.applied.append(held.target.location.z)

    with Registration(extension.package, (raise_object,), log=Telemetry).opened() as enabled:
        idname = raise_object.idname(settled(enabled))
        assert bpy.ops.ed.undo_push(message="Before the gesture") == {"FINISHED"}
        held.send("MOUSEMOVE", 0)
        override = bpy.context.temp_override(window=window.native, area=area, region=region)
        assert settled(call_operator(idname, {}, context="INVOKE_DEFAULT", override=override)) == {"RUNNING_MODAL"}
        yield held


# --- [TESTS] ----------------------------------------------------------------------------


def test_escape_puts_back_what_a_gesture_previewed(extension: Extension, window: Window, scene: bpy.types.Scene) -> None:
    """The status bar shows the gesture while it runs, and nothing it moved stays moved."""
    with _tracking(extension, window, scene) as held:
        window.until(lambda: bool(held.displayed))
        held.drag()
        held.send("ESC", held.travel)
        held.wait_for_end()
        assert (held.target.location.z, held.applied, held.released) == (START, [], [START])


def test_a_click_applies_the_last_movement_as_one_undo_step(extension: Extension, window: Window, scene: bpy.types.Scene) -> None:
    """The click itself moves the pointer once more, and the operator runs over the height it leads to."""
    with _tracking(extension, window, scene) as held:
        held.drag()
        end = held.travel + 11
        held.send("LEFTMOUSE", end)
        held.wait_for_end()
        assert (held.applied, held.released) == ([START + end], [START])

        for change, height in ((bpy.ops.ed.undo, START), (bpy.ops.ed.redo, START + end)):
            held.step_history(change)
            assert held.target.location.z == height


def test_undo_ends_a_gesture_without_restoring_into_the_data_it_brings_back(extension: Extension, window: Window, scene: bpy.types.Scene) -> None:
    """Undo during a gesture releases it at once. The object it moved is gone afterwards, so a restore or another preview would fail."""
    with _tracking(extension, window, scene) as held:
        held.drag()
        held.step_history(bpy.ops.ed.undo)
        assert held.released == [START]

        held.send("MOUSEMOVE", held.travel + 9)
        held.wait_for_end()
        assert held.name not in bpy.data.objects
        assert not held.applied


def test_disabling_the_extension_puts_back_what_a_running_gesture_previewed(extension: Extension, window: Window, scene: bpy.types.Scene) -> None:
    """An upgrade in place can meet a gesture halfway, and Blender drops the operator without asking it."""
    with _tracking(extension, window, scene) as held:
        held.drag()
    held.wait_for_end()
    assert (held.target.location.z, held.applied, held.released) == (START, [], [START])
