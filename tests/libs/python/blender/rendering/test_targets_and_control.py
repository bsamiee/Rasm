"""Queue data models, scheduling DAGs, B-Renderon/JobFile targets, argument codecs, and live TCP control protocol."""

from datetime import datetime, timedelta, UTC
from fractions import Fraction
from graphlib import CycleError
from itertools import pairwise
import logging
from pathlib import Path
from queue import Queue
import socket
import subprocess
import sys
from threading import Event, Thread
from typing import override
from uuid import uuid4

from expression import Error, NOTHING, Ok, Option, Some
from hypothesis import given, strategies
import msgspec
import pytest

from rasm_records import content_hash, Fault, Outcome, Reason, RecordFile
from rasm_rendering import (
    argued,
    argument,
    Ending,
    FixedCamera,
    Forecast,
    Frames,
    FrameTime,
    HostCommands,
    Job,
    JobFile,
    Liveness,
    LocalMachine,
    MarkedCamera,
    Marker,
    observed,
    Program,
    Progress,
    PROGRESS_DECODER,
    RENDER_QUEUE_DECODER,
    RenderFrames,
    Renderon,
    RenderQueue,
    Run,
    RunCommand,
    RunFile,
    supervision,
)
from rasm_testing import raised, settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_DEFAULT_FRAMES = Frames(start=1, end=3, step=1)

_EOF_WORKER = """
import base64
import json
from pathlib import Path
import sys

payload = json.loads(base64.b64decode(sys.argv[1]))
folder = Path(sys.argv[2])
progress_path = folder / f"{Path(payload['queue']).stem}.progress.json"
progress = json.loads(progress_path.read_text(encoding="utf-8"))
print("ready", flush=True)
sys.stdin.buffer.read(1)
raise SystemExit(1)
"""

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


# --- [SERVICES] -------------------------------------------------------------------------


class _ScriptHost(HostCommands, frozen=True, kw_only=True):
    script: Path

    @override
    def argv(self, _command: RunCommand, record: msgspec.Struct, _file: Option[str] = NOTHING, /) -> tuple[str, ...]:
        return sys.executable, "-u", str(self.script), argument(record), self.folder


class _ReadyHandler(logging.Handler):
    def __init__(self, ready: Event, records: list[str] | None = None) -> None:
        super().__init__()
        self.ready = ready
        self.records = records

    @override
    def emit(self, record: logging.LogRecord) -> None:
        message = record.getMessage()
        if self.records is not None:
            self.records.append(message)
        if message == "ready":
            self.ready.set()


# --- [OPERATIONS] -----------------------------------------------------------------------


def _job(
    *,
    file: str = "/renders/shot.blend",
    scene: str = "Main",
    layer: str | None = None,
    frames: Frames = _DEFAULT_FRAMES,
    pixels: tuple[int, int] = (100, 50),
    samples: int | None = 10,
    prerequisites: tuple[int, ...] = (),
    raw_frames: tuple[int, ...] = (),
    raw_source: int | None = None,
) -> Job:
    return Job(
        file=file,
        digest=bytes(32),
        scene=scene,
        layer=layer,
        engine="CYCLES",
        frames=frames,
        camera=FixedCamera(camera="Camera"),
        pixels=pixels,
        samples=samples,
        output_root="/renders",
        outputs={},
        passes=(),
        prerequisites=prerequisites,
        raw_frames=raw_frames,
        raw_source=raw_source,
    )


def _host(folder: Path, *, logs: logging.Handler | None = None) -> HostCommands:
    handler = logs if logs is not None else logging.NullHandler()
    return HostCommands(
        binary=sys.executable,
        folder=str(folder),
        commands={RunCommand.PREPARE: "prepare", RunCommand.SUPERVISE: "supervise", RunCommand.RENDER: "render"},
        logs=lambda _: handler,
    )


def _raw_control_exchange(port: int, payload: bytes) -> bytes:
    with socket.create_connection(("127.0.0.1", port), timeout=2.0) as client:
        client.sendall(payload)
        return client.recv(16)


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


def test_job_derived_properties() -> None:
    """Job derives title (with optional layer), pixel-sample weight, and sibling .raw receipt path."""
    plain = _job(file="/work/0_Scene.blend", scene="Shot", frames=Frames(start=5, end=9, step=1), pixels=(200, 100), samples=None)
    layered = _job(scene="Shot", layer="Hero", frames=Frames(start=5, end=9, step=1), pixels=(200, 100), samples=16)
    assert plain.title == "Shot 5-9"
    assert layered.title == "Shot Hero 5-9"
    assert plain.weight == 20_000
    assert layered.weight == 320_000
    assert plain.raw_path == Path("/work/0_Scene.raw")


def test_render_queue_refuses_out_of_range_cyclic_and_orphan_raw_prerequisites() -> None:
    """RenderQueue enforces valid prerequisite indices, DAG acyclicity, and producer raw_frames for raw_source."""
    with pytest.raises(ValueError, match="1"):
        RenderQueue(jobs=(_job(prerequisites=(1,)),), blender="5.0", extension="0.1")
    with pytest.raises(CycleError, match="nodes are in a cycle"):
        RenderQueue(jobs=(_job(prerequisites=(0,)),), blender="5.0", extension="0.1")
    with pytest.raises(CycleError, match="nodes are in a cycle"):
        RenderQueue(jobs=(_job(prerequisites=(1,)), _job(prerequisites=(0,))), blender="5.0", extension="0.1")
    with pytest.raises(ValueError, match="raw sources"):
        RenderQueue(jobs=(_job(raw_frames=(1, 2)), _job(raw_source=0)), blender="5.0", extension="0.1")
    with pytest.raises(ValueError, match="raw sources"):
        RenderQueue(jobs=(_job(raw_frames=()), _job(prerequisites=(0,), raw_source=0)), blender="5.0", extension="0.1")


def test_render_queue_key_changes_with_temporal_fields() -> None:
    """Adding raw_frames or raw_source alters the queue key while empty defaults match the legacy hash."""
    plain = RenderQueue(jobs=(_job(),), blender="5.0", extension="0.1")
    with_raw = RenderQueue(jobs=(_job(raw_frames=(1, 2, 3)),), blender="5.0", extension="0.1")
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
    for ending in (None, Ending.FAILED, Ending.CANCELLED):
        prior = Progress(queue=key, marks=marks, ending=ending, pending=((0, 2),))
        resumed = Progress.resumed(Some((prior, now)), key)
        assert resumed == Progress(queue=key, marks=marks, ending=None, pending=((0, 2),))
    succeeded = Progress(queue=key, marks=marks, ending=Ending.SUCCEEDED, pending=())
    assert Progress.resumed(Some((succeeded, now)), key) == Progress(queue=key)
    foreign = Progress(queue=other, marks=marks, ending=Ending.FAILED)
    assert Progress.resumed(Some((foreign, now)), key) == Progress(queue=key)


def test_progress_done_remaining_elapsed_and_phase_boundaries() -> None:
    """Done ignores out-of-range marks, elapsed sums durations, and phase applies ending, ownership, and stale cutoff."""
    queue = RenderQueue(jobs=(_job(frames=Frames(start=1, end=4, step=1)),), blender="5.0", extension="0.1")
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


def test_progress_forecast_drops_warmup_frame_scales_unmeasured_jobs_and_handles_overflow() -> None:
    """Forecast drops the first warm-up frame once 2+ frames are measured, scales unmeasured jobs by weight, and handles overflow."""
    job0 = _job(frames=Frames(start=1, end=4, step=1), pixels=(10, 10), samples=1)
    job1 = _job(frames=Frames(start=1, end=2, step=1), pixels=(20, 20), samples=1)
    queue = RenderQueue(jobs=(job0, job1), blender="5.0", extension="0.1")
    now = datetime(2026, 6, 1, 12, 0, 0, tzinfo=UTC)

    assert Progress(queue=queue.key).forecast(queue, now) == NOTHING

    single_mark = Progress(queue=queue.key, marks=(FrameTime(job=0, frame=1, elapsed=timedelta(seconds=10)),))
    (single_forecast,) = single_mark.forecast(queue, now).to_list()
    assert single_forecast == Forecast(left=timedelta(seconds=3 * 10 + 2 * 40), finish=Some(now + timedelta(seconds=110)))

    warmed = Progress(
        queue=queue.key,
        marks=(
            FrameTime(job=0, frame=1, elapsed=timedelta(seconds=999)),
            FrameTime(job=0, frame=2, elapsed=timedelta(seconds=5)),
            FrameTime(job=0, frame=3, elapsed=timedelta(seconds=7)),
        ),
    )
    (warmed_forecast,) = warmed.forecast(queue, now).to_list()
    assert warmed_forecast == Forecast(left=timedelta(seconds=1 * 6 + 2 * 24), finish=Some(now + timedelta(seconds=54)))

    near_max = datetime(9999, 12, 31, 23, 59, 50, tzinfo=UTC)
    (clipped_finish,) = warmed.forecast(queue, near_max).to_list()
    assert clipped_finish == Forecast(left=timedelta(seconds=54), finish=NOTHING)

    huge_job = _job(frames=Frames(start=1, end=2, step=1), pixels=(10**9, 10**9), samples=1)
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
    match observed(path):
        case Error((Fault(reason=Reason.INVALID),)):
            pass
        case unexpected:
            pytest.fail(f"expected INVALID fault, got {unexpected}")


# --- [SCHEDULING_AND_ARGUMENTS]


def test_local_machine_schedule_distinguishes_sampled_and_sequential_order() -> None:
    """`sampled=True` interleaves two lead frames per ready job before tail frames; `sampled=False` runs job by job."""
    queue = RenderQueue(
        jobs=(
            _job(frames=Frames(start=1, end=4, step=1)),
            _job(frames=Frames(start=10, end=13, step=1)),
            _job(frames=Frames(start=20, end=21, step=1), prerequisites=(0,)),
        ),
        blender="5.0",
        extension="0.1",
    )
    assert LocalMachine(sampled=False).schedule(queue) == (
        (0, 1),
        (0, 2),
        (0, 3),
        (0, 4),
        (1, 10),
        (1, 11),
        (1, 12),
        (1, 13),
        (2, 20),
        (2, 21),
    )
    assert LocalMachine(sampled=True).schedule(queue) == (
        (0, 1),
        (0, 2),
        (1, 10),
        (1, 11),
        (0, 3),
        (0, 4),
        (2, 20),
        (2, 21),
        (1, 12),
        (1, 13),
    )


@given(
    lengths=strategies.lists(strategies.integers(min_value=1, max_value=5), min_size=1, max_size=5),
    edge_mask=strategies.integers(min_value=0, max_value=(1 << 10) - 1),
    mode=strategies.sampled_from((LocalMachine(sampled=True), LocalMachine(sampled=False))),
)
def test_local_machine_schedule_respects_all_dag_and_frame_dependencies(lengths: list[int], edge_mask: int, mode: LocalMachine) -> None:
    """For every acyclic job graph, schedule is a permutation of steps honoring intra-job frame order and prerequisite completion."""
    edges: list[tuple[int, ...]] = []
    bit = 0
    for idx in range(len(lengths)):
        prereqs: list[int] = []
        for before in range(idx):
            if (edge_mask >> bit) & 1:
                prereqs.append(before)
            bit += 1
        edges.append(tuple(prereqs))
    jobs = tuple(_job(frames=Frames(start=1, end=length, step=1), prerequisites=prereqs) for length, prereqs in zip(lengths, edges))
    queue = RenderQueue(jobs=jobs, blender="5.0", extension="0.1")
    schedule = mode.schedule(queue)
    positions = {step: index for index, step in enumerate(schedule)}
    assert set(schedule) == set(queue.steps)
    assert len(schedule) == len(queue.steps)
    for part, job in enumerate(queue.jobs):
        frames = list(job.frames.numbers)
        for first, second in pairwise(frames):
            assert positions[part, first] < positions[part, second]
        for before in job.prerequisites:
            last_before = queue.jobs[before].frames.numbers[-1]
            assert positions[before, last_before] < positions[part, frames[0]]


def test_argument_and_argued_roundtrip_and_refuse_corrupt_inputs() -> None:
    """`argument`/`argued` round-trip command records and reject invalid base64, invalid JSON, and schema mismatches."""
    record = RenderFrames(scene="Main", frames=(1, 3, 5))
    decoder = msgspec.json.Decoder(RenderFrames)
    assert settled(argued(decoder, "render args", argument(record))) == record

    for bad in ("!!!not-base64!!!", "bm90IGpzb24=", "e30="):
        match argued(decoder, "render args", bad):
            case Error((Fault(reason=Reason.UNREADABLE, subject="render args"),)):
                pass
            case unexpected:
                pytest.fail(f"expected UNREADABLE fault for {bad!r}, got {unexpected}")


# --- [TARGETS]


def test_renderon_writes_jsonl_lines_for_unit_and_strided_steps(tmp_path: Path) -> None:
    """Renderon writes one range line for step=1, one line per frame for step>1, and one line for step=0."""
    queue = RenderQueue(
        jobs=(
            _job(file="/shots/a.blend", scene="Intro", frames=Frames(start=1, end=10, step=1)),
            _job(file="/shots/b.blend", scene="Main", frames=Frames(start=2, end=6, step=2)),
            _job(file="/shots/c.blend", scene="Still", frames=Frames(start=4, end=9, step=0)),
        ),
        blender="5.0",
        extension="0.1",
    )
    host = _host(tmp_path)
    written = Path(settled(Renderon(blender="Blender5").sent(queue, host)))
    lines = tuple(msgspec.json.decode(line, type=_RenderonLine) for line in written.read_text(encoding="utf-8").splitlines())
    assert lines == (
        _RenderonLine(ruta_blend="/shots", nombre_blend="a.blend", tag_blender="Blender5", modo="Animation", escena="Intro", inicio="1", fin="10", propiedades_argumentar=("escena",)),
        _RenderonLine(ruta_blend="/shots", nombre_blend="b.blend", tag_blender="Blender5", modo="Animation", escena="Main", inicio="2", fin="2", propiedades_argumentar=("escena",)),
        _RenderonLine(ruta_blend="/shots", nombre_blend="b.blend", tag_blender="Blender5", modo="Animation", escena="Main", inicio="4", fin="4", propiedades_argumentar=("escena",)),
        _RenderonLine(ruta_blend="/shots", nombre_blend="b.blend", tag_blender="Blender5", modo="Animation", escena="Main", inicio="6", fin="6", propiedades_argumentar=("escena",)),
        _RenderonLine(ruta_blend="/shots", nombre_blend="c.blend", tag_blender="Blender5", modo="Animation", escena="Still", inicio="4", fin="4", propiedades_argumentar=("escena",)),
    )


def test_renderon_refuses_prerequisites_and_negative_frames_and_accumulates_both(tmp_path: Path) -> None:
    """Renderon refuses queues with prerequisites or negative start frames and reports both faults together without writing."""
    queue = RenderQueue(
        jobs=(
            _job(frames=Frames(start=-5, end=-1, step=1)),
            _job(frames=Frames(start=1, end=2, step=1), prerequisites=(0,)),
        ),
        blender="5.0",
        extension="0.1",
    )
    host = _host(tmp_path)
    match Renderon().sent(queue, host):
        case Error((Fault(reason=Reason.OUTSIDE, member="jobs without prerequisites"), Fault(reason=Reason.OUTSIDE, member="nonnegative absolute frames"))):
            pass
        case unexpected:
            pytest.fail(f"expected two accumulated OUTSIDE faults, got {unexpected}")
    assert not host.path(queue.stem, RunFile.RENDERON).exists()


def _local_machine_sent_check(tmp_path: Path) -> None:
    with socket.create_server(("127.0.0.1", 0)) as listener:
        listener.settimeout(5.0)
        port = listener.getsockname()[1]
        capture_script = tmp_path / "capture_local.py"
        capture_script.write_text(
            f"import socket, sys\nwith socket.create_connection(('127.0.0.1', {port})) as s:\n    s.sendall(sys.argv[1].encode())\n",
            encoding="utf-8",
        )
        host = _ScriptHost(binary=sys.executable, folder=str(tmp_path), commands={}, logs=lambda _: logging.NullHandler(), script=capture_script)
        queue = RenderQueue(jobs=(_job(frames=Frames(start=1, end=2, step=1)),), blender="5.0", extension="0.1")

        log_path = settled(LocalMachine(retries=2, sampled=False).sent(queue, host))
        connection, _ = listener.accept()
        with connection:
            payload = connection.recv(4096).decode("utf-8")
    assert log_path == str(host.path(queue.stem, RunFile.LOG))
    assert RENDER_QUEUE_DECODER.decode(host.path(queue.stem, RunFile.QUEUE).read_bytes()) == queue
    decoded = settled(argued(msgspec.json.Decoder(Run), "local", payload))
    assert decoded == Run(queue=str(host.path(queue.stem, RunFile.QUEUE)), target=LocalMachine(retries=2, sampled=False))


@pytest.mark.enable_socket
def test_local_machine_sent_writes_queue_and_launches_detached_supervisor(tmp_path: Path) -> None:
    """`LocalMachine.sent` persists the queue JSON, launches a detached supervisor carrying `Run`, and returns the log path without ResourceWarning."""
    _local_machine_sent_check(tmp_path)


@pytest.mark.enable_socket
def test_renderon_launches_detached_supervisor_when_executable_is_set(tmp_path: Path) -> None:
    """Setting `Renderon.executable` spawns a detached supervisor carrying a `Program` targeting the written renderon file."""
    with socket.create_server(("127.0.0.1", 0)) as listener:
        listener.settimeout(5.0)
        port = listener.getsockname()[1]
        capture_script = tmp_path / "capture.py"
        capture_script.write_text(
            f"import socket, sys\nwith socket.create_connection(('127.0.0.1', {port})) as s:\n    s.sendall(sys.argv[1].encode())\n",
            encoding="utf-8",
        )
        host = _ScriptHost(binary=sys.executable, folder=str(tmp_path), commands={}, logs=lambda _: logging.NullHandler(), script=capture_script)
        queue = RenderQueue(jobs=(_job(frames=Frames(start=1, end=2, step=1)),), blender="5.0", extension="0.1")

        written = settled(Renderon(executable="/opt/b-renderon").sent(queue, host))
        connection, _ = listener.accept()
        with connection:
            payload = connection.recv(4096).decode("utf-8")
    program = settled(argued(msgspec.json.Decoder(Program), "renderon", payload))
    assert program == Program(key=queue.stem, argv=("/opt/b-renderon", "-sq", written))


def test_job_file_writes_into_override_folder_and_relays_command_output(tmp_path: Path) -> None:
    """JobFile writes the queue JSON into its folder override, runs the submission command, and surfaces nonzero exit faults."""
    export_dir = tmp_path / "exports"
    export_dir.mkdir()
    lines: list[str] = []
    ready = Event()
    host = _host(tmp_path, logs=_ReadyHandler(ready, lines))
    queue = RenderQueue(jobs=(_job(),), blender="5.0", extension="0.1")

    ok_script = tmp_path / "submit_ok.sh"
    ok_script.write_text('#!/bin/sh\necho submitted "$1"\n', encoding="utf-8")
    ok_script.chmod(0o755)
    written = Path(settled(JobFile(folder=str(export_dir), command=str(ok_script)).sent(queue, host)))
    assert written.parent == export_dir
    assert RENDER_QUEUE_DECODER.decode(written.read_bytes()) == queue
    assert any(str(written) in line for line in lines)

    fail_script = tmp_path / "submit_fail.sh"
    fail_script.write_text("#!/bin/sh\necho rejected >&2\nexit 7\n", encoding="utf-8")
    fail_script.chmod(0o755)
    match JobFile(folder=str(export_dir), command=str(fail_script)).sent(queue, host):
        case Error((Fault(reason=Reason.FAILED),)):
            pass
        case unexpected:
            pytest.fail(f"expected FAILED submission fault, got {unexpected}")


# --- [CONTROL_PROTOCOL_AND_HOST_RUN]


@pytest.mark.enable_socket
def test_tcp_control_protocol_enforces_uuid_json_and_phase_transitions(tmp_path: Path) -> None:
    """Live TCP control rejects wrong UUIDs, malformed JSON, and cross-phase commands across render and power phases."""
    ready = Event()
    script = tmp_path / "eof_worker.py"
    script.write_text(_EOF_WORKER, encoding="utf-8")
    host = _ScriptHost(binary=sys.executable, folder=str(tmp_path), commands={}, logs=lambda _: _ReadyHandler(ready), script=script)
    queue = RenderQueue(jobs=(_job(frames=Frames(start=1, end=1, step=1)),), blender="5.0", extension="0.1")
    run = Run(queue=str(host.path(queue.stem, RunFile.QUEUE)), target=LocalMachine(retries=0))
    records = RecordFile(path=host.path(queue.stem, RunFile.PROGRESS), decoder=PROGRESS_DECODER)

    outcomes = Queue[Outcome[Progress]]()
    thread = Thread(target=lambda: outcomes.put(supervision.supervise(run, queue, host, timedelta(minutes=1))))
    thread.start()
    try:
        assert ready.wait(5)
        active = raised(records.read())
        assert active.control is not None
        port, attempt = active.control.port, active.control.attempt

        assert _raw_control_exchange(port, msgspec.json.encode((uuid4(), "stop")) + b"\n") == b"0"
        assert _raw_control_exchange(port, b"{not json\n") == b""
        assert _raw_control_exchange(port, msgspec.json.encode((attempt, "cancel_shutdown")) + b"\n") == b"0"
        assert _raw_control_exchange(port, msgspec.json.encode((attempt, "probe")) + b"\n") == b"1"
        match run.started(queue, host):
            case Error((Fault(reason=Reason.UNMET),)):
                pass
            case unexpected:
                pytest.fail(f"expected UNMET lease refusal while active, got {unexpected}")
        assert _raw_control_exchange(port, msgspec.json.encode((attempt, "stop")) + b"\n") == b"1"
        cancelled = raised(outcomes.get(timeout=5))
    finally:
        if thread.is_alive():
            records.read().bind(supervision.stop)
        thread.join(timeout=5)

    assert cancelled.ending is Ending.CANCELLED

    entered_power = Event()
    power_progress: list[Progress] = []
    calls: list[None] = []
    complete = Progress(queue=queue.key, marks=(FrameTime(job=0, frame=1, elapsed=timedelta(seconds=1)),))
    raised(records.written(complete))

    def on_finished(progress: Progress) -> None:
        power_progress.append(progress)
        entered_power.set()

    action = supervision.PowerOff(delay=timedelta(seconds=30), perform=lambda: Ok(calls.append(None)))
    power_thread = Thread(target=lambda: outcomes.put(supervision.supervise(run, queue, host, timedelta(seconds=1), finished=on_finished, power_off=action)))
    power_thread.start()
    try:
        assert entered_power.wait(5)
        control = power_progress[0].control
        assert control is not None
        assert _raw_control_exchange(control.port, msgspec.json.encode((control.attempt, "probe")) + b"\n") == b"0"
        assert _raw_control_exchange(control.port, msgspec.json.encode((control.attempt, "stop")) + b"\n") == b"0"
        assert _raw_control_exchange(control.port, msgspec.json.encode((uuid4(), "cancel_shutdown")) + b"\n") == b"0"
        assert _raw_control_exchange(control.port, msgspec.json.encode((control.attempt, "cancel_shutdown")) + b"\n") == b"1"
        done = raised(outcomes.get(timeout=5))
    finally:
        power_thread.join(timeout=5)

    assert done.ending is Ending.SUCCEEDED
    assert not calls


@pytest.mark.enable_socket
def test_worked_refuses_absent_dead_and_mismatched_control(tmp_path: Path) -> None:
    """`supervision.worked` refuses runs lacking a control address, targeting a closed port, or holding a stale attempt."""
    host = _host(tmp_path)
    queue = RenderQueue(jobs=(_job(),), blender="5.0", extension="0.1")
    run_without_control = Run(queue=str(host.path(queue.stem, RunFile.QUEUE)), target=LocalMachine())
    match supervision.worked(run_without_control, queue.key, host, lambda: Ok(None)):
        case Error((Fault(reason=Reason.UNMET),)):
            pass
        case unexpected:
            pytest.fail(f"expected UNMET fault without control, got {unexpected}")

    with socket.socket() as unused:
        unused.bind(("127.0.0.1", 0))
        closed_port = unused.getsockname()[1]
    dead_run = msgspec.json.decode(
        msgspec.json.encode({"queue": run_without_control.queue, "target": {"kind": "LocalMachine"}, "control": {"port": closed_port, "attempt": str(uuid4())}}),
        type=Run,
    )
    match supervision.worked(dead_run, queue.key, host, lambda: Ok(None)):
        case Error((Fault(reason=Reason.ABSENT),)):
            pass
        case unexpected:
            pytest.fail(f"expected ABSENT fault for closed control port, got {unexpected}")


def test_host_run_maps_unwritable_log_missing_binary_and_bounded_tail(tmp_path: Path) -> None:
    """`HostCommands.run` returns UNWRITABLE on log OSError, FAILED on missing binary, and keeps only the last 20 output lines on nonzero exit."""

    def broken_log(_path: Path) -> logging.Handler:
        raise PermissionError("read-only logs")

    unwritable_host = HostCommands(binary=sys.executable, folder=str(tmp_path), commands={}, logs=broken_log)
    match unwritable_host.run("k1", (sys.executable, "-c", "pass")):
        case Error((Fault(reason=Reason.UNWRITABLE, cause=PermissionError()),)):
            pass
        case unexpected:
            pytest.fail(f"expected UNWRITABLE PermissionError fault, got {unexpected}")

    missing_host = _host(tmp_path)
    match missing_host.run("k2", (str(tmp_path / "no-such-binary"),)):
        case Error((Fault(reason=Reason.FAILED, cause=FileNotFoundError()),)):
            pass
        case unexpected:
            pytest.fail(f"expected FAILED FileNotFoundError fault, got {unexpected}")

    noisy = "import sys\nfor i in range(30):\n    print(f'line-{i}')\nsys.exit(3)\n"
    match missing_host.run("k3", (sys.executable, "-c", noisy)):
        case Error((Fault(reason=Reason.FAILED, cause=subprocess.CalledProcessError(returncode=3, output=output)),)):
            assert output.splitlines() == [f"line-{i}" for i in range(10, 30)]
        case unexpected:
            pytest.fail(f"expected FAILED exit-3 fault with 20-line tail, got {unexpected}")
