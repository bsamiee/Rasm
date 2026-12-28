"""Worker launch, queue export and process control."""

import base64
from collections.abc import Callable
from functools import partial
from io import StringIO
import logging
from pathlib import Path
import socket
import subprocess
import sys

import msgspec
from opentelemetry.sdk.trace import TracerProvider
import pytest

from rasm.records.faults import Reason
from rasm.render_jobs.queues.files import RunFile
from rasm.render_jobs.queues.inventory import Frames, Job, RENDER_QUEUE_DECODER, RenderQueue
from rasm.render_jobs.workers.commands import HostCommands, Program
from rasm.render_jobs.workers.processes import spawned
from rasm.render_jobs.workers.supervision import Machine, Run
from rasm.render_jobs.workers.targets import JobFile, Renderon
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _captured_submission(render_worker: Callable[[str], HostCommands], target: Machine | Renderon, queue: RenderQueue) -> tuple[HostCommands, str, str]:
    with socket.create_server(("127.0.0.1", 0)) as listener:
        listener.settimeout(5.0)
        port = listener.getsockname()[1]
        host = render_worker(f"import socket, sys\nwith socket.create_connection(('127.0.0.1', {port})) as s:\n    s.sendall(sys.argv[-1].encode())\n")
        written = settled(target.sent(queue, host))
        connection, _ = listener.accept()
        with connection, connection.makefile(encoding="utf-8") as payload:
            return host, written, payload.read()


# --- [TESTS] ----------------------------------------------------------------------------

# --- [TARGETS]


def test_renderon_writes_jsonl_lines_for_unit_and_strided_steps(make_job: partial[Job], host: HostCommands) -> None:
    """B-Renderon accepts contiguous ranges, with separate jobs for strided frames."""
    queue = RenderQueue(
        jobs=(
            make_job(file="/shots/a.blend", scene="Intro", frames=Frames(start=1, end=10, step=1)),
            make_job(file="/shots/b.blend", scene="Main", frames=Frames(start=2, end=6, step=2)),
            make_job(file="/shots/c.blend", scene="Still", frames=Frames(start=4, end=9, step=0)),
        ),
        blender="5.0",
        extension="0.1",
    )
    written = Path(settled(Renderon(blender="Blender5").sent(queue, host)))
    rows = msgspec.json.Decoder(dict[str, str | list[str]]).decode_lines(written.read_bytes())
    assert all(row["tag_blender"] == "Blender5" and row["modo"] == "Animation" and row["propiedades_argumentar"] == ["escena"] for row in rows)
    assert [(row["ruta_blend"], row["nombre_blend"], row["escena"], row["inicio"], row["fin"]) for row in rows] == [
        ("/shots", "a.blend", "Intro", "1", "10"),
        *(("/shots", "b.blend", "Main", str(frame), str(frame)) for frame in range(2, 7, 2)),
        ("/shots", "c.blend", "Still", "4", "4"),
    ]


def test_renderon_refuses_prerequisites_and_negative_frames_and_accumulates_both(make_job: partial[Job], host: HostCommands) -> None:
    """Renderon refuses queues with prerequisites or negative start frames and reports both faults together without writing."""
    queue = RenderQueue(jobs=(make_job(frames=Frames(start=-5, end=-1, step=1)), make_job(frames=Frames(start=1, end=2, step=1), prerequisites=(0,))), blender="5.0", extension="0.1")
    faults = refused(Renderon().sent(queue, host), Reason.OUTSIDE)
    assert tuple((fault.reason, fault.member) for fault in faults) == ((Reason.OUTSIDE, "jobs without prerequisites"), (Reason.OUTSIDE, "nonnegative absolute frames"))
    assert not host.files.path(queue.stem, RunFile.RENDERON).exists()


@pytest.mark.enable_socket
def test_machine_sent_writes_queue_and_launches_detached_supervisor(render_worker: Callable[[str], HostCommands], make_job: partial[Job]) -> None:
    """A local submission persists its queue and sends a Run to its detached supervisor."""
    queue = RenderQueue(jobs=(make_job(frames=Frames(start=1, end=2, step=1)),), blender="5.0", extension="0.1")
    target = Machine(retries=2, sampled=False)
    host, written, payload = _captured_submission(render_worker, target, queue)
    assert written == str(host.files.path(queue.stem, RunFile.LOG))
    path = host.files.inventory(queue.stem).path
    assert RENDER_QUEUE_DECODER.decode(path.read_bytes()) == queue
    assert msgspec.json.Decoder(Run).decode(base64.b64decode(payload)) == Run(queue=str(path), target=target)


@pytest.mark.enable_socket
def test_renderon_launches_detached_supervisor_when_executable_is_set(render_worker: Callable[[str], HostCommands], make_job: partial[Job]) -> None:
    """A configured executable receives a Program pointing to the written Renderon queue."""
    queue = RenderQueue(jobs=(make_job(frames=Frames(start=1, end=2, step=1)),), blender="5.0", extension="0.1")
    host, written, payload = _captured_submission(render_worker, Renderon(executable="/opt/b-renderon"), queue)
    assert written == str(host.files.path(queue.stem, RunFile.RENDERON))
    assert msgspec.json.Decoder(Program).decode(base64.b64decode(payload)) == Program(key=queue.stem, argv=("/opt/b-renderon", "-sq", written))


def test_job_file_writes_into_override_folder_and_relays_command_output(make_job: partial[Job], host: HostCommands, tmp_path: Path) -> None:
    """JobFile writes the queue JSON into its folder override, runs the submission command, and surfaces nonzero exit faults."""
    export_dir = tmp_path / "exports"
    export_dir.mkdir()
    output = StringIO()
    host = msgspec.structs.replace(host, logs=lambda _: logging.StreamHandler(output))
    queue = RenderQueue(jobs=(make_job(),), blender="5.0", extension="0.1")

    submit = JobFile(folder=str(export_dir), command=sys.executable, arguments=("-c", "import sys; print(sys.argv[-1])"))
    written = Path(settled(submit.sent(queue, host)))
    assert written.parent == export_dir
    assert RENDER_QUEUE_DECODER.decode(written.read_bytes()) == queue
    assert str(written) in output.getvalue()

    reject = msgspec.structs.replace(submit, arguments=("-c", "import sys; sys.exit(7)"))
    fault = refused(reject.sent(queue, host), Reason.FAILED, cause=subprocess.CalledProcessError)[0]
    assert isinstance(fault.cause, subprocess.CalledProcessError)
    assert fault.cause.returncode == 7


# --- [PROCESSES]


def test_worker_inherits_the_active_span_and_caller_environment() -> None:
    """A program started inside a trace reads its parent and the caller's variables, the live trace outranking a stale one."""
    tracer = TracerProvider(shutdown_on_exit=False).get_tracer("render")
    program = (sys.executable, "-c", "import os; print(os.environ['TRACEPARENT'], os.environ['OCIO'])")
    with tracer.start_as_current_span("submit") as span:
        context = span.get_span_context()
        child = settled(spawned(program, environment={"TRACEPARENT": "stale", "OCIO": "studio.ocio"}))
    printed, _ = child.communicate(timeout=10)
    assert printed.decode().split() == [f"00-{context.trace_id:032x}-{context.span_id:016x}-{context.trace_flags:02x}", "studio.ocio"]


def test_host_run_maps_unwritable_log_missing_binary_and_bounded_tail(host: HostCommands, tmp_path: Path) -> None:
    """`HostCommands.run` returns UNWRITABLE on log OSError, FAILED on missing binary, and keeps only the last 20 output lines on nonzero exit."""

    def broken_log(_path: Path) -> logging.Handler:
        raise PermissionError("read-only logs")

    unwritable_host = msgspec.structs.replace(host, logs=broken_log)
    assert len(refused(unwritable_host.run("k1", (sys.executable, "-c", "pass")), Reason.UNWRITABLE, cause=PermissionError)) == 1

    assert len(refused(host.run("k2", (str(tmp_path / "no-such-binary"),)), Reason.FAILED, cause=FileNotFoundError)) == 1

    noisy = "import sys\nfor i in range(30):\n    print(f'line-{i}')\nsys.exit(3)\n"
    fault, *extra = refused(host.run("k3", (sys.executable, "-c", noisy)), Reason.FAILED, cause=subprocess.CalledProcessError)
    assert not extra
    assert isinstance(fault.cause, subprocess.CalledProcessError)
    assert fault.cause.returncode == 3
    assert fault.cause.output.splitlines() == [f"line-{i}" for i in range(10, 30)]
