"""Each way a gesture that moves an object can end."""

from collections.abc import Callable, Generator
from contextlib import contextmanager
from dataclasses import dataclass, field
from typing import Final, TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option

from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.operators.modal import Gesture, Modal, Travel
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
    """An object a gesture raises by the pointer's travel to the right in pixels, and what the gesture called on the way."""

    window: Window
    name: str
    travel: int
    previewed: list[tuple[int, int]] = field(default_factory=list)
    displayed: list[float] = field(default_factory=list)
    applied: list[float] = field(default_factory=list)
    released: list[float] = field(default_factory=list)

    @property
    def target(self) -> bpy.types.Object:
        return bpy.data.objects[self.name]

    def send(self, kind: "rna_enums.EventTypeItems", dx: int = 0, dy: int = 0) -> None:
        self.window.send(kind, "NOTHING" if kind == "MOUSEMOVE" else "PRESS", dx=dx, dy=dy)

    def drag(self, dy: int = 0) -> None:
        """Moves the pointer past the drag threshold and waits for the preview."""
        self.send("MOUSEMOVE", self.travel, dy)
        self.window.until(lambda: (self.travel, dy) in self.previewed, describe=lambda: self.previewed)
        assert self.target.location.z == START + self.travel

    def wait_for_end(self) -> None:
        self.window.until(lambda: not any(self.window.native.modal_operators), describe=lambda: list(self.window.native.modal_operators))

    def step_history(self, change: Callable[[], object]) -> None:
        area, region = self.window.area()
        with bpy.context.temp_override(window=self.window.native, area=area, region=region):
            assert change() == {"FINISHED"}


@contextmanager
def _tracking(extension: Extension, window: Window, scene: bpy.types.Scene, /, *, native_region: bool = False) -> Generator[_Tracking]:
    """Starts the gesture over the object, from an editor alone or from a region of it."""
    area, region = window.area()
    target = bpy.data.objects.new("Tracked", None)
    target.location.z = START
    scene.collection.objects.link(target)
    held = _Tracking(window=window, name=target.name, travel=window.drag_threshold + 13)

    def preview(_call: Call, start: float, travel: Travel) -> Outcome[Option[str]]:
        if travel.dragged:
            held.target.location.z = start + travel.dx
            held.previewed.append((travel.dx, travel.dy))
        return Ok(NOTHING)

    def restore(_call: Call, start: float) -> Outcome[None]:
        held.target.location.z = start
        return Ok(None)

    def release(_call: Call, start: float) -> Outcome[None]:
        held.released.append(start)
        return Ok(None)

    gesture = Modal[float](
        gesture=Gesture.TRACK,
        begin=lambda _call, _travel: Ok(held.target.location.z),
        preview=preview,
        restore=restore,
        status=lambda _layout, _context, start, _addon: held.displayed.append(start),
        release=release,
    )

    @Operator.of(invoke=gesture)
    def raise_object(_call: Call) -> None:
        held.applied.append(held.target.location.z)

    with Registration(extension.package, (raise_object,), log=Telemetry).opened() as enabled:
        idname = raise_object.idname(settled(enabled))
        assert bpy.ops.ed.undo_push(message="Before the gesture") == {"FINISHED"}
        held.send("MOUSEMOVE")
        override = bpy.context.temp_override(window=window.native, area=area, region=region if native_region else None)
        assert settled(call_operator(idname, {}, context="INVOKE_DEFAULT", override=override)) == {"RUNNING_MODAL"}
        yield held


# --- [TESTS] ----------------------------------------------------------------------------


def test_modal_track_cancel_restores_and_releases(extension: Extension, window: Window, scene: bpy.types.Scene) -> None:
    """The status bar shows where the gesture began while it runs. Escape puts the object back there and runs nothing."""
    with _tracking(extension, window, scene) as held:
        window.until(lambda: bool(held.displayed))
        assert held.displayed[-1] == START
        held.drag(11)
        held.send("ESC", held.travel, 11)
        held.wait_for_end()
        assert (held.target.location.z, held.applied, held.released) == (START, [], [START])


def test_modal_track_commit_undo_and_redo(extension: Extension, window: Window, scene: bpy.types.Scene) -> None:
    """The click itself moves the pointer once more, the operator runs once over the height it leads to, and the whole is one undo step."""
    with _tracking(extension, window, scene) as held:
        held.drag(7)
        end = held.travel + 11
        held.send("LEFTMOUSE", end, 9)
        held.wait_for_end()
        assert held.previewed[-1] == (end, 9)
        assert (held.target.location.z, held.applied, held.released) == (START + end, [START + end], [START])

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


def test_unregister_releases_the_active_modal_operator(extension: Extension, window: Window, scene: bpy.types.Scene) -> None:
    """An upgrade in place can meet a gesture halfway, and Blender drops the operator without asking it."""
    with _tracking(extension, window, scene, native_region=True) as held:
        held.drag()
        assert not held.released
    held.wait_for_end()
    assert (held.target.location.z, held.applied, held.released) == (START, [], [START])
