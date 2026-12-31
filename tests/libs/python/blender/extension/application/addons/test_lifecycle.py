"""What an enabled extension keeps alive across files, runs without a window and writes to its log."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from pathlib import Path

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec
import pytest

from rasm.addons.addon import Addon
from rasm.addons.drawing.overlays import Overlay, RedrawSignal
from rasm.addons.lifecycle.callbacks import Handler, Subscription
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.registration.declarations import Declarations, Registration
from rasm.addons.screens.areas import AreaQuery
from rasm.blender_host.addons import Registered
from rasm.blender_host.plugin import BlendFile, Extension
from rasm.blender_host.windows import Window
from rasm.datablocks.evaluation.updates import publish_rna
from rasm.records.faults import Fault, Outcome, Reason
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _shown() -> bpy.types.Scene:
    scene = bpy.context.scene
    assert scene is not None
    return scene


# --- [FIXTURES] -------------------------------------------------------------------------


@contextmanager
def _watching(extension: Extension, window: Window, /) -> Generator[tuple[Callable[[int], None], RedrawSignal, Callable[[], tuple[int, int, int]]]]:
    """Registers a subscription, a timer and a drawing that each note the frame they meet.

    Yields:
        The call that waits for all three at a frame and for the drawing once more as the signal fires, the signal, and how often each has run.
    """
    notified: list[int] = []
    ticked: list[int] = []
    drawn: list[tuple[int, int]] = []
    revision = 0
    signal = RedrawSignal()

    def changed() -> Outcome[None]:
        notified.append(_shown().frame_current)
        return Ok(None)

    def tick() -> Outcome[float | None]:
        ticked.append(_shown().frame_current)
        return Ok(0.0)

    def read(_addon: Addon, _context: bpy.types.Context) -> Outcome[Option[tuple[int, int]]]:
        return Ok(Some((_shown().frame_current, revision)))

    def observe(frame: int) -> None:
        nonlocal revision
        _shown().frame_current = frame
        window.until(lambda: frame in notified and (frame, revision) in drawn and ticked.count(frame) >= 2, describe=lambda: (notified, drawn, ticked[-5:]))
        revision += 1
        expected = (frame, revision)
        assert expected not in drawn
        settled(signal.fired())
        window.until(lambda: expected in drawn, describe=lambda: drawn)

    def ticking(addon: Addon) -> Declarations:
        addon.scheduler.repeat(tick)
        return ()

    member = "frame_current"
    overlay = Overlay(area=AreaQuery(space=bpy.types.SpaceView3D), read=read, draw=lambda state, _canvas: drawn.append(state), triggers=((bpy.types.Scene, member), signal), respect_overlays=False)
    with Registration(extension.package, (overlay, Subscription(bpy.types.Scene, (member,), changed), ticking), log=Telemetry).opened() as enabled:
        settled(enabled)
        yield observe, signal, lambda: (len(notified), len(drawn), len(ticked))


# --- [TESTS] ----------------------------------------------------------------------------

# --- [CALLBACKS]


def test_callbacks_survive_file_reload(extension: Extension, window: Window, blend_file: BlendFile) -> None:
    """A subscription, a timer and a drawing run before and after a file opens, though Blender drops message bus subscriptions with the file it replaces."""
    with _watching(extension, window) as (observe, _, counts):
        observe(17)
        before = counts()[0]
        publish_rna((bpy.types.Scene, "frame_current"))
        window.until(lambda: counts()[0] > before, describe=counts)
        blend_file.save()
        _shown().frame_current = 19
        assert blend_file.open().frame_current == 17
        observe(23)


def test_callbacks_survive_undo(extension: Extension, window: Window, scene: bpy.types.Scene) -> None:
    """The same three still run once an undo has replaced the data they read."""
    moved = bpy.data.objects.new("Moved", None)
    moved.location.z = 2.0
    scene.collection.objects.link(moved)
    name = moved.name

    with _watching(extension, window) as (observe, _, _):
        observe(11)
        assert bpy.ops.ed.undo_push(message="Before move") == {"FINISHED"}
        moved.location.z = 13.0
        assert bpy.ops.ed.undo_push(message="After move") == {"FINISHED"}
        assert bpy.ops.ed.undo() == {"FINISHED"}
        assert bpy.data.objects[name].location.z == 2.0
        observe(29)


def test_callbacks_silent_after_unregister(extension: Extension, window: Window, blend_file: BlendFile) -> None:
    """Once released, none of the three runs again, at once or in a file opened later, while those of another registration do."""
    with _watching(extension, window) as (observe, signal, counts):
        observe(7)
        blend_file.save()

    before = counts()

    def verify_silent(frame: int) -> None:
        with _watching(extension, window) as (observe, _, _):
            settled(signal.fired())
            observe(frame)
            assert counts() == before

    verify_silent(37)
    blend_file.open()
    verify_silent(41)


def test_handler_skips_runtime_scenes_of_every_extension(registered: Registered, scene: bpy.types.Scene) -> None:
    """A preview another extension renders in a scene of its own changes frames unnoticed, a scene of the file does not."""
    seen: list[tuple[str, int]] = []

    def on_frame(target: bpy.types.Scene) -> Outcome[None]:
        seen.append((target.name, target.frame_current))
        return Ok(None)

    registered((Handler(bpy.app.handlers.frame_change_post, on_frame),))
    scene.frame_set(3)
    preview = bpy.data.scenes.new("Preview")
    preview.is_runtime_data = True
    preview.frame_set(4)
    scene.frame_set(9)
    assert seen == [(scene.name, 3), (scene.name, 9)]


# --- [RUNTIME]


def test_resource_lifecycle_and_load_post_renewal(extension: Extension, blend_file: BlendFile) -> None:
    """A value is read while its extension is enabled alone, renewed as a file opens and closed once, and a file opened later brings nothing back."""
    closed: list[int] = []

    @contextmanager
    def made(_addon: Addon) -> Generator[int]:
        with ExitStack() as cleanup:
            cleanup.callback(closed.append, 1)
            yield 1

    state = Resource[int](made=made, renewed=lambda value: value + 10)
    with Registration(extension.package, (state,), log=Telemetry).opened() as enabled:
        addon = settled(enabled)
        assert state[addon] == 1
        blend_file.reload()
        assert state[addon] == 11

    assert (state.get(addon), closed) == (NOTHING, [1])
    blend_file.open()
    assert (state.get(addon), closed) == (NOTHING, [1])


def test_background_work_runs_in_order_to_its_end_inside_the_call(addon: Addon) -> None:
    """A headless script that packs a thousand files finds each of them copied once the call returns."""
    copied: list[int] = []

    def copying() -> Generator[float, None, Outcome[None]]:
        for file in range(1000):
            copied.append(file)
            yield file / 1000
        return Ok(None)

    settled(addon.scheduler.run(copying()))
    assert copied == list(range(1000))


# --- [LOGS]


def test_repeated_fault_is_logged_once(tmp_path: Path) -> None:
    """A span returns the refusal of its work as it is, and a drawing that fails at every redraw writes one entry."""
    fault = Fault.of(Reason.INVALID, "Light meter", "no reading")
    with Telemetry("light_meter", tmp_path, service="light_meter", version="1.0.0") as log:
        assert log.traced("measure", lambda: Error(fault)) == Error(fault)
        log.record(fault)
        log.record(fault)
        assert log.path.read_text(encoding="utf-8").count("no reading") == 1


def test_offline_command_logs_in_the_trace_it_was_started_in(addon: Addon, monkeypatch: pytest.MonkeyPatch) -> None:
    """Workers of one render on several machines share its trace, also on a machine that may not go online."""
    trace_id = "0af7651916cd43dd8448eb211c80319c"
    monkeypatch.setenv("TRACEPARENT", f"00-{trace_id}-b7ad6b7169203331-01")
    assert not bpy.app.online_access
    with addon.log.commanded("probe_worker"):
        settled(addon.log.traced("probe", lambda: Ok(addon.log.logger.info("Worked"))))
        path = addon.log.path
    entries = map(msgspec.json.decode, path.read_bytes().splitlines())
    assert [entry["trace_id"] for entry in entries if entry["body"] == "Worked"] == [trace_id]
