"""Queue data models, scheduling DAGs, B-Renderon/JobFile targets, argument codecs, and live TCP control protocol."""

import base64
from collections.abc import Callable
from datetime import datetime, timedelta, UTC
from fractions import Fraction
from functools import partial
from graphlib import CycleError
from io import StringIO
from itertools import pairwise
import logging
from pathlib import Path
import socket
import subprocess
import sys
from threading import Event
from uuid import uuid4

from expression import NOTHING, Ok, Some
from hypothesis import given, strategies
import msgspec
import pytest

from rasm.records.faults import Reason
from rasm.records.stores import content_hash, RecordFile
from rasm.rendering.batch import supervision
from rasm.rendering.batch.host import HostCommands, Program, RunFile
from rasm.rendering.batch.processes import traced_environment
from rasm.rendering.batch.queue import Ending, Forecast, Frames, FrameTime, Job, Liveness, MarkedCamera, Marker, observed, Progress, PROGRESS_DECODER, RENDER_QUEUE_DECODER, RenderFrames, RenderQueue
from rasm.rendering.batch.supervision import LocalMachine, Run
from rasm.rendering.batch.targets import JobFile, Renderon
from rasm.rendering.errors import RenderReason
from rasm.testing.outcomes import refused, settled

# --- [MODELS] ---------------------------------------------------------------------------


class _RenderonLine(msgspec.Struct, frozen=True, kw_only=True):
    """Decoded B-Renderon JSONL queue line."""

    ruta_blend: str
    nombre_blend: str
    tag_blender: str
    modo: str
    escena: str
    inicio: str
    fin: str
    propiedades_argumentar: tuple[str, ...]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [QUEUE_MODELS]


def test_frames_range_validation_and_step_semantics() -> None:
    """Frames refuses start > end, treats step=0 as a single frame at start, and preserves negative ranges."""
    with pytest.raises(ValueError, match="10"):
        Frames(start=10, end=5, step=1)
    with pytest.raises(msgspec.ValidationError, match=">= 0"):
        msgspec.convert({"start": 1, "end": 5, "step": -1}, Frames)
    assert list(Frames(start=7, end=20, step=0).numbers) == [7]
    assert list(Frames(start=1, end=5, step=2).numbers) == [1, 3, 5]
    assert list(Frames(start=-6, end=-2, step=2).numbers) == [-6, -4, -2]


def test_marked_camera_resolves_markers_before_first_between_and_fallback() -> None:
    """MarkedCamera picks the latest marker <= frame, falls back to the earliest marker before the first, then scene camera."""
    camera = MarkedCamera(camera="SceneCam", markers=(Marker(frame=20, camera="CamB"), Marker(frame=10, camera="CamA"), Marker(frame=30, camera="CamC")))
    assert camera.at(1) == Some("CamA")
    assert camera.at(10) == Some("CamA")
    assert camera.at(19) == Some("CamA")
    assert camera.at(20) == Some("CamB")
    assert camera.at(29) == Some("CamB")
    assert camera.at(50) == Some("CamC")
    assert MarkedCamera(camera="SceneCam").at(5) == Some("SceneCam")
    assert MarkedCamera().at(5) == NOTHING


def test_job_derived_properties(make_job: partial[Job]) -> None:
    """Job derives title (with optional layer), pixel-sample weight, and sibling .raw receipt path."""
    plain = make_job(file="/work/0_Scene.blend", scene="Shot", frames=Frames(start=5, end=9, step=1), pixels=(200, 100), samples=None)
    layered = make_job(scene="Shot", layer="Hero", frames=Frames(start=5, end=9, step=1), pixels=(200, 100), samples=16)
    assert plain.title == "Shot 5-9"
    assert layered.title == "Shot Hero 5-9"
    assert plain.weight == 20_000
    assert layered.weight == 320_000
    assert plain.raw_path == Path("/work/0_Scene.raw")


def test_render_queue_refuses_out_of_range_cyclic_and_orphan_raw_prerequisites(make_job: partial[Job]) -> None:
    """RenderQueue enforces valid prerequisite indices, DAG acyclicity, and producer raw_frames for raw_source."""
    with pytest.raises(ValueError, match="1"):
        RenderQueue(jobs=(make_job(prerequisites=(1,)),), blender="5.0", extension="0.1")
    with pytest.raises(CycleError, match="nodes are in a cycle"):
        RenderQueue(jobs=(make_job(prerequisites=(0,)),), blender="5.0", extension="0.1")
    with pytest.raises(CycleError, match="nodes are in a cycle"):
        RenderQueue(jobs=(make_job(prerequisites=(1,)), make_job(prerequisites=(0,))), blender="5.0", extension="0.1")
    with pytest.raises(ValueError, match="raw sources"):
        RenderQueue(jobs=(make_job(raw_frames=(1, 2)), make_job(raw_source=0)), blender="5.0", extension="0.1")
    with pytest.raises(ValueError, match="raw sources"):
        RenderQueue(jobs=(make_job(raw_frames=()), make_job(prerequisites=(0,), raw_source=0)), blender="5.0", extension="0.1")


def test_render_queue_key_changes_with_temporal_fields(make_job: partial[Job]) -> None:
    """Adding raw_frames or raw_source alters the queue key while empty defaults match the legacy hash."""
    plain = RenderQueue(jobs=(make_job(),), blender="5.0", extension="0.1")
    with_raw = RenderQueue(jobs=(make_job(raw_frames=(1, 2, 3)),), blender="5.0", extension="0.1")
    assert plain.key != with_raw.key
    assert plain.stem == plain.key.hex()


# --- [PROGRESS_AND_FORECAST]


def test_progress_resumed_preserves_unfinished_matching_queue_and_resets_otherwise() -> None:
    """Unfinished progress for the same queue resumes its marks and pending steps; succeeded or foreign queues start fresh."""
    key = content_hash(RenderQueue, "q1")
    other = content_hash(RenderQueue, "q2")
    now = datetime.now(UTC)
    marks = (FrameTime(job=0, frame=1, elapsed=timedelta(seconds=2)),)

    assert Progress.resumed(NOTHING, key) == Progress(queue=key)
    pending = ((0, 2),)
    incomplete = tuple(Progress(queue=key, marks=marks, ending=ending, pending=pending) for ending in (None, Ending.FAILED, Ending.CANCELLED))
    assert [Progress.resumed(Some((prior, now)), key) for prior in incomplete] == [Progress(queue=key, marks=marks, pending=pending)] * len(incomplete)
    succeeded = Progress(queue=key, marks=marks, ending=Ending.SUCCEEDED, pending=())
    assert Progress.resumed(Some((succeeded, now)), key) == Progress(queue=key)
    foreign = Progress(queue=other, marks=marks, ending=Ending.FAILED)
    assert Progress.resumed(Some((foreign, now)), key) == Progress(queue=key)


def test_progress_done_remaining_elapsed_and_phase_boundaries(make_job: partial[Job]) -> None:
    """Done ignores out-of-range marks, elapsed sums durations, and phase applies ending, ownership, and stale cutoff."""
    queue = RenderQueue(jobs=(make_job(frames=Frames(start=1, end=4, step=1)),), blender="5.0", extension="0.1")
    marks = (
        FrameTime(job=0, frame=1, elapsed=timedelta(seconds=2)),
        FrameTime(job=0, frame=3, elapsed=timedelta(seconds=4)),
        FrameTime(job=9, frame=1, elapsed=timedelta(seconds=1)),
        FrameTime(job=0, frame=99, elapsed=timedelta(seconds=1)),
    )
    progress = Progress(queue=queue.key, marks=marks)
    assert progress.elapsed == timedelta(seconds=8)
    assert progress.remaining(queue) == ((0, 2), (0, 4))
    assert progress.done(queue) == Fraction(2, 4)

    now = datetime(2026, 6, 1, 12, 0, 0, tzinfo=UTC)
    stale = timedelta(seconds=30)
    assert progress.phase(now - timedelta(seconds=29), now, stale, owned=False) is Liveness.ACTIVE
    assert progress.phase(now - stale, now, stale, owned=False) is Liveness.STOPPED
    assert progress.phase(now - timedelta(hours=1), now, stale, owned=True) is Liveness.ACTIVE
    finished = msgspec.structs.replace(progress, ending=Ending.CANCELLED)
    assert finished.phase(now, now, stale, owned=True) is Ending.CANCELLED


def test_progress_forecast_drops_warmup_frame_scales_unmeasured_jobs_and_handles_overflow(make_job: partial[Job]) -> None:
    """Forecast drops the first warm-up frame once 2+ frames are measured, scales unmeasured jobs by weight, and handles overflow."""
    job0 = make_job(frames=Frames(start=1, end=4, step=1), pixels=(10, 10), samples=1)
    job1 = make_job(frames=Frames(start=1, end=2, step=1), pixels=(20, 20), samples=1)
    queue = RenderQueue(jobs=(job0, job1), blender="5.0", extension="0.1")
    now = datetime(2026, 6, 1, 12, 0, 0, tzinfo=UTC)

    assert Progress(queue=queue.key).forecast(queue, now) == NOTHING

    single_mark = Progress(queue=queue.key, marks=(FrameTime(job=0, frame=1, elapsed=timedelta(seconds=10)),))
    (single_forecast,) = single_mark.forecast(queue, now).to_list()
    assert single_forecast == Forecast(left=timedelta(seconds=3 * 10 + 2 * 40), finish=Some(now + timedelta(seconds=110)))

    warmed = Progress(
        queue=queue.key,
        marks=(FrameTime(job=0, frame=1, elapsed=timedelta(seconds=999)), FrameTime(job=0, frame=2, elapsed=timedelta(seconds=5)), FrameTime(job=0, frame=3, elapsed=timedelta(seconds=7))),
    )
    (warmed_forecast,) = warmed.forecast(queue, now).to_list()
    assert warmed_forecast == Forecast(left=timedelta(seconds=1 * 6 + 2 * 24), finish=Some(now + timedelta(seconds=54)))

    near_max = datetime(9999, 12, 31, 23, 59, 50, tzinfo=UTC)
    (clipped_finish,) = warmed.forecast(queue, near_max).to_list()
    assert clipped_finish == Forecast(left=timedelta(seconds=54), finish=NOTHING)

    huge_job = make_job(frames=Frames(start=1, end=2, step=1), pixels=(10**9, 10**9), samples=1)
    huge_queue = RenderQueue(jobs=(job0, huge_job), blender="5.0", extension="0.1")
    assert single_mark.forecast(huge_queue, now) == NOTHING


def test_observed_reads_absent_valid_and_corrupt_progress_files(tmp_path: Path) -> None:
    """`observed` returns NOTHING when absent, progress with UTC mtime when valid, and INVALID on corrupt JSON."""
    path = tmp_path / "run.progress.json"
    assert settled(observed(path)) == NOTHING
    progress = Progress(queue=content_hash(RenderQueue, "obs"))
    settled(RecordFile(path=path, decoder=PROGRESS_DECODER).written(progress))
    (loaded, mtime) = settled(observed(path)).to_list()[0]
    assert loaded == progress
    assert mtime.tzinfo is UTC
    path.write_text("{corrupt", encoding="utf-8")
    assert len(refused(observed(path), Reason.INVALID)) == 1


# --- [SCHEDULING_AND_ARGUMENTS]


def test_local_machine_schedule_distinguishes_sampled_and_sequential_order(make_job: partial[Job]) -> None:
    """`sampled=True` interleaves two lead frames per ready job before tail frames; `sampled=False` runs job by job."""
    queue = RenderQueue(
        jobs=(make_job(frames=Frames(start=1, end=4, step=1)), make_job(frames=Frames(start=10, end=13, step=1)), make_job(frames=Frames(start=20, end=21, step=1), prerequisites=(0,))),
        blender="5.0",
        extension="0.1",
    )
    assert LocalMachine(sampled=False).schedule(queue) == ((0, 1), (0, 2), (0, 3), (0, 4), (1, 10), (1, 11), (1, 12), (1, 13), (2, 20), (2, 21))
    assert LocalMachine().schedule(queue) == ((0, 1), (0, 2), (1, 10), (1, 11), (0, 3), (0, 4), (2, 20), (2, 21), (1, 12), (1, 13))


@given(
    lengths=strategies.lists(strategies.integers(min_value=1, max_value=5), min_size=1, max_size=5),
    edge_mask=strategies.integers(min_value=0, max_value=(1 << 10) - 1),
    mode=strategies.sampled_from((LocalMachine(), LocalMachine(sampled=False))),
)
def test_local_machine_schedule_respects_all_dag_and_frame_dependencies(make_job: partial[Job], lengths: list[int], edge_mask: int, mode: LocalMachine) -> None:
    """For every acyclic job graph, schedule is a permutation of steps honoring intra-job frame order and prerequisite completion."""
    edges = tuple(tuple(before for before in range(idx) if edge_mask & (1 << (idx * (idx - 1) // 2 + before))) for idx in range(len(lengths)))
    jobs = tuple(make_job(frames=Frames(start=1, end=length, step=1), prerequisites=prereqs) for length, prereqs in zip(lengths, edges))
    queue = RenderQueue(jobs=jobs, blender="5.0", extension="0.1")
    schedule = mode.schedule(queue)
    positions = {step: index for index, step in enumerate(schedule)}
    assert set(schedule) == set(queue.steps)
    assert len(schedule) == len(queue.steps)
    assert all(positions[part, first] < positions[part, second] for part, job in enumerate(queue.jobs) for first, second in pairwise(job.frames.numbers))
    assert all(positions[before, queue.jobs[before].frames.numbers[-1]] < positions[part, job.frames.numbers[0]] for part, job in enumerate(queue.jobs) for before in job.prerequisites)


def test_host_commands_encoded_roundtrip_and_traced_environment() -> None:
    """`HostCommands.encoded` round-trips base64 JSON records and `traced_environment` injects uppercase W3C trace keys."""
    record = RenderFrames(scene="Main", frames=(1, 3, 5))
    decoder = msgspec.json.Decoder(RenderFrames)
    encoded = HostCommands.encoded(record)
    assert decoder.decode(base64.b64decode(encoded)) == record
    env = traced_environment()
    assert all(key == key.upper() for key in env if key.lower() in {"traceparent", "tracestate", "baggage"})


# --- [TARGETS]


def test_renderon_writes_jsonl_lines_for_unit_and_strided_steps(make_job: partial[Job], make_host: partial[HostCommands]) -> None:
    """Renderon writes one range line for step=1, one line per frame for step>1, and one line for step=0."""
    queue = RenderQueue(
        jobs=(
            make_job(file="/shots/a.blend", scene="Intro", frames=Frames(start=1, end=10, step=1)),
            make_job(file="/shots/b.blend", scene="Main", frames=Frames(start=2, end=6, step=2)),
            make_job(file="/shots/c.blend", scene="Still", frames=Frames(start=4, end=9, step=0)),
        ),
        blender="5.0",
        extension="0.1",
    )
    host = make_host()
    written = Path(settled(Renderon(blender="Blender5").sent(queue, host)))
    lines = tuple(msgspec.json.decode(line, type=_RenderonLine) for line in written.read_text(encoding="utf-8").splitlines())
    assert lines == (
        _RenderonLine(ruta_blend="/shots", nombre_blend="a.blend", tag_blender="Blender5", modo="Animation", escena="Intro", inicio="1", fin="10", propiedades_argumentar=("escena",)),
        _RenderonLine(ruta_blend="/shots", nombre_blend="b.blend", tag_blender="Blender5", modo="Animation", escena="Main", inicio="2", fin="2", propiedades_argumentar=("escena",)),
        _RenderonLine(ruta_blend="/shots", nombre_blend="b.blend", tag_blender="Blender5", modo="Animation", escena="Main", inicio="4", fin="4", propiedades_argumentar=("escena",)),
        _RenderonLine(ruta_blend="/shots", nombre_blend="b.blend", tag_blender="Blender5", modo="Animation", escena="Main", inicio="6", fin="6", propiedades_argumentar=("escena",)),
        _RenderonLine(ruta_blend="/shots", nombre_blend="c.blend", tag_blender="Blender5", modo="Animation", escena="Still", inicio="4", fin="4", propiedades_argumentar=("escena",)),
    )


def test_renderon_refuses_prerequisites_and_negative_frames_and_accumulates_both(make_job: partial[Job], make_host: partial[HostCommands]) -> None:
    """Renderon refuses queues with prerequisites or negative start frames and reports both faults together without writing."""
    queue = RenderQueue(jobs=(make_job(frames=Frames(start=-5, end=-1, step=1)), make_job(frames=Frames(start=1, end=2, step=1), prerequisites=(0,))), blender="5.0", extension="0.1")
    host = make_host()
    faults = refused(Renderon().sent(queue, host), Reason.OUTSIDE)
    assert tuple((fault.reason, fault.member) for fault in faults) == ((Reason.OUTSIDE, "jobs without prerequisites"), (Reason.OUTSIDE, "nonnegative absolute frames"))
    assert not host.path(queue.stem, RunFile.RENDERON).exists()


def _captured_submission(render_worker: Callable[[str], tuple[HostCommands, Event, list[str]]], target: LocalMachine | Renderon, queue: RenderQueue) -> tuple[HostCommands, str, str]:
    with socket.create_server(("127.0.0.1", 0)) as listener:
        listener.settimeout(5.0)
        port = listener.getsockname()[1]
        host, _, _ = render_worker(f"import socket, sys\nwith socket.create_connection(('127.0.0.1', {port})) as s:\n    s.sendall(sys.argv[1].encode())\n")
        written = settled(target.sent(queue, host))
        connection, _ = listener.accept()
        with connection:
            return host, written, connection.recv(4096).decode("utf-8")


@pytest.mark.enable_socket
def test_local_machine_sent_writes_queue_and_launches_detached_supervisor(render_worker: Callable[[str], tuple[HostCommands, Event, list[str]]], make_job: partial[Job]) -> None:
    """A local submission persists its queue and sends a Run to its detached supervisor."""
    queue = RenderQueue(jobs=(make_job(frames=Frames(start=1, end=2, step=1)),), blender="5.0", extension="0.1")
    target = LocalMachine(retries=2, sampled=False)
    host, written, payload = _captured_submission(render_worker, target, queue)
    assert written == str(host.path(queue.stem, RunFile.LOG))
    path = host.path(queue.stem, RunFile.QUEUE)
    assert RENDER_QUEUE_DECODER.decode(path.read_bytes()) == queue
    assert msgspec.json.Decoder(Run).decode(base64.b64decode(payload)) == Run(queue=str(path), target=target)


@pytest.mark.enable_socket
def test_renderon_launches_detached_supervisor_when_executable_is_set(render_worker: Callable[[str], tuple[HostCommands, Event, list[str]]], make_job: partial[Job]) -> None:
    """A configured executable receives a Program pointing to the written Renderon queue."""
    queue = RenderQueue(jobs=(make_job(frames=Frames(start=1, end=2, step=1)),), blender="5.0", extension="0.1")
    host, written, payload = _captured_submission(render_worker, Renderon(executable="/opt/b-renderon"), queue)
    assert written == str(host.path(queue.stem, RunFile.RENDERON))
    assert msgspec.json.Decoder(Program).decode(base64.b64decode(payload)) == Program(key=queue.stem, argv=("/opt/b-renderon", "-sq", written))


def test_job_file_writes_into_override_folder_and_relays_command_output(make_job: partial[Job], make_host: partial[HostCommands], tmp_path: Path) -> None:
    """JobFile writes the queue JSON into its folder override, runs the submission command, and surfaces nonzero exit faults."""
    export_dir = tmp_path / "exports"
    export_dir.mkdir()
    output = StringIO()
    host = make_host(logs=lambda _: logging.StreamHandler(output))
    queue = RenderQueue(jobs=(make_job(),), blender="5.0", extension="0.1")

    ok_script = tmp_path / "submit_ok.sh"
    ok_script.write_text('#!/bin/sh\necho submitted "$1"\n', encoding="utf-8")
    ok_script.chmod(0o755)
    written = Path(settled(JobFile(folder=str(export_dir), command=str(ok_script)).sent(queue, host)))
    assert written.parent == export_dir
    assert RENDER_QUEUE_DECODER.decode(written.read_bytes()) == queue
    assert str(written) in output.getvalue()

    fail_script = tmp_path / "submit_fail.sh"
    fail_script.write_text("#!/bin/sh\necho rejected >&2\nexit 7\n", encoding="utf-8")
    fail_script.chmod(0o755)
    assert len(refused(JobFile(folder=str(export_dir), command=str(fail_script)).sent(queue, host), Reason.FAILED)) == 1


# --- [CONTROL_PROTOCOL_AND_HOST_RUN]


@pytest.mark.enable_socket
def test_worked_refuses_absent_and_dead_control(make_job: partial[Job], make_host: partial[HostCommands]) -> None:
    """`supervision.worked` refuses runs without a control address or targeting a closed port."""
    host = make_host()
    queue = RenderQueue(jobs=(make_job(),), blender="5.0", extension="0.1")
    run_without_control = Run(queue=str(host.path(queue.stem, RunFile.QUEUE)), target=LocalMachine())
    assert len(refused(supervision.worked(run_without_control, queue.key, host, lambda: Ok(None)), Reason.UNMET)) == 1

    with socket.socket() as unused:
        unused.bind(("127.0.0.1", 0))
        closed_port = unused.getsockname()[1]
    dead_run = msgspec.json.decode(msgspec.json.encode({"queue": run_without_control.queue, "target": {"kind": "LocalMachine"}, "control": {"port": closed_port, "attempt": str(uuid4())}}), type=Run)
    assert len(refused(supervision.worked(dead_run, queue.key, host, lambda: Ok(None)), RenderReason.UNREACHABLE)) == 1


def test_host_run_maps_unwritable_log_missing_binary_and_bounded_tail(make_host: partial[HostCommands], tmp_path: Path) -> None:
    """`HostCommands.run` returns UNWRITABLE on log OSError, FAILED on missing binary, and keeps only the last 20 output lines on nonzero exit."""

    def broken_log(_path: Path) -> logging.Handler:
        raise PermissionError("read-only logs")

    unwritable_host = make_host(logs=broken_log)
    assert len(refused(unwritable_host.run("k1", (sys.executable, "-c", "pass")), Reason.UNWRITABLE, cause=PermissionError)) == 1

    missing_host = make_host()
    assert len(refused(missing_host.run("k2", (str(tmp_path / "no-such-binary"),)), Reason.FAILED, cause=FileNotFoundError)) == 1

    noisy = "import sys\nfor i in range(30):\n    print(f'line-{i}')\nsys.exit(3)\n"
    fault, *extra = refused(missing_host.run("k3", (sys.executable, "-c", noisy)), Reason.FAILED, cause=subprocess.CalledProcessError)
    assert not extra
    assert isinstance(fault.cause, subprocess.CalledProcessError)
    assert fault.cause.returncode == 3
    assert fault.cause.output.splitlines() == [f"line-{i}" for i in range(10, 30)]
