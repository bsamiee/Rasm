"""What an enabled extension keeps alive across files, runs without a window and writes to its log."""

from collections.abc import Callable, Generator
from contextlib import contextmanager
from pathlib import Path

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec
import pytest

from rasm.addons.addon import Addon
from rasm.addons.drawing.canvas import Canvas
from rasm.addons.drawing.overlays import Overlay
from rasm.addons.lifecycle.callbacks import Handler, Subscription, Timer
from rasm.addons.lifecycle.logs import Log
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.registration.declarations import Registration
from rasm.addons.screens.areas import AreaQuery
from rasm.addons.theme import Metrics
from rasm.blend_files.jobs import FileJob
from rasm.blender_host.addons import Registered
from rasm.blender_host.plugin import BlendFile, Extension
from rasm.blender_host.windows import Window
from rasm.records.faults import Fault, Outcome, Reason
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


@contextmanager
def _watching(extension: Extension, window: Window, /) -> Generator[tuple[Callable[[int], None], tuple[list[int], ...]]]:
    """Registers a subscription, a timer and a drawing, which each note the frame they meet, and gives the call that waits for all three at another frame."""
    noted: tuple[list[int], list[int], list[int]] = ([], [], [])
    notified, ticked, drawn = noted

    def shown() -> bpy.types.Scene:
        scene = bpy.context.scene
        assert scene is not None
        return scene

    def changed() -> Outcome[None]:
        notified.append(shown().frame_current)
        return Ok(None)

    def tick() -> Outcome[float | None]:
        ticked.append(shown().frame_current)
        return Ok(0.0)

    def read(_metrics: Metrics) -> Outcome[Option[int]]:
        return Ok(Some(shown().frame_current))

    def draw(frame: int, _canvas: Canvas) -> None:
        drawn.append(frame)

    def observe(frame: int) -> None:
        shown().frame_current = frame
        window.until(lambda: all(frame in frames for frames in noted), describe=lambda: noted)

    member = "frame_current"
    overlay = Overlay(area=AreaQuery(space=bpy.types.SpaceView3D), read=read, draw=draw, triggers=((bpy.types.Scene, member),), respect_overlays=False)
    with Registration(extension.package, (overlay, Subscription(bpy.types.Scene, (member,), changed), Timer(tick)), log=Telemetry).opened() as enabled:
        settled(enabled)
        yield observe, noted


# --- [TESTS] ----------------------------------------------------------------------------

# --- [FILES]


def test_callbacks_run_across_a_file_load_until_the_extension_is_disabled(extension: Extension, window: Window, blend_file: BlendFile) -> None:
    """Blender drops message bus subscriptions with the file it replaces. Changes after the release reach the callbacks of another registration alone."""
    with _watching(extension, window) as (observe, noted):
        observe(17)
        blend_file.reload()
        observe(23)
    met = tuple(map(len, noted))

    with _watching(extension, window) as (observe, _):
        observe(37)
    assert tuple(map(len, noted)) == met


def test_a_resource_is_renewed_with_the_file_and_released_with_the_extension(extension: Extension, blend_file: BlendFile) -> None:
    """A value holding data of the old file is replaced as the new one opens, and nobody reads it once its scope closed."""
    closed: list[int] = []

    @contextmanager
    def made(_addon: Addon) -> Generator[int]:
        try:
            yield 1
        finally:
            closed.append(1)

    state = Resource[int](made=made, renewed=lambda value: value + 10)
    with Registration(extension.package, (state,), log=Telemetry).opened() as enabled:
        addon = settled(enabled)
        blend_file.reload()
        assert (state[addon], closed) == (11, [])
    assert (state.get(addon), closed) == (NOTHING, [1])


def test_a_handler_passes_over_scenes_an_extension_keeps_for_itself(registered: Registered, scene: bpy.types.Scene) -> None:
    """A preview another extension renders in a scene of its own changes frames unnoticed, a scene of the file does not."""
    seen: list[int] = []

    def on_frame(target: bpy.types.Scene) -> Outcome[None]:
        seen.append(target.frame_current)
        return Ok(None)

    registered((Handler(bpy.app.handlers.frame_change_post, on_frame),))
    preview = bpy.data.scenes.new("Preview")
    preview.is_runtime_data = True
    preview.frame_set(4)
    scene.frame_set(9)
    assert seen == [9]


# --- [BACKGROUND]


def test_background_work_runs_to_its_end_inside_the_call(addon: Addon, tmp_path: Path) -> None:
    """A headless script that packs a thousand files finds each of them copied once the call returns."""
    copied: list[int] = []

    def copying() -> Generator[None, None, Outcome[None]]:
        for file in range(1000):
            copied.append(file)
            yield
        return Ok(None)

    settled(addon.scheduler.run(FileJob(target=tmp_path, steps=copying())))
    assert len(copied) == 1000


# --- [LOGS]


def test_a_fault_is_logged_once_for_each_open_file(tmp_path: Path, blend_file: BlendFile) -> None:
    """A drawing that fails at every redraw writes one entry, and one more after another file opened."""
    fault = Fault.of(Reason.INVALID, "Light meter", "no reading")
    with Log("light_meter", tmp_path, service="light_meter", version="1.0.0") as log:

        def entries() -> int:
            log.record(fault)
            log.record(fault)
            return log.path.read_text(encoding="utf-8").count("no reading")

        assert entries() == 1
        blend_file.reload()
        assert entries() == 2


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
