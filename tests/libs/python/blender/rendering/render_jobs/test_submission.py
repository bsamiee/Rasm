"""Queues sent to machines and other programs, and how programs are launched."""

import base64
from functools import partial
import logging
from pathlib import Path
import subprocess
import sys
from threading import Event

import msgspec
from opentelemetry.sdk.trace import ReadableSpan, TracerProvider
import pytest

from rasm.records.faults import Reason
from rasm.render_jobs.queues.files import QueueFile, RunFile
from rasm.render_jobs.queues.inventory import Frames, Job, RenderQueue
from rasm.render_jobs.queues.progress import Progress
from rasm.render_jobs.workers.commands import HostCommands, Program, RunCommand
from rasm.render_jobs.workers.processes import spawn
from rasm.render_jobs.workers.supervision import Run, RunSettings
from rasm.render_jobs.workers.targets import JobFile, Machine, MachinePool, Renderon, Submission
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def supervisor(host: HostCommands) -> HostCommands:
    """Starts supervisors that print the record they were given and what they inherit."""
    source = "import os, sys; print(sys.argv[-1], os.environ.get('TRACEPARENT'), os.environ.get('OCIO'), os.environ.get('NAME'))"
    return msgspec.structs.replace(host, commands={RunCommand.SUPERVISE: ("-c", source)}, environment={"OCIO": "/show/color config.ocio"})


def _printed(file: QueueFile, count: int) -> list[list[str]]:
    """Reads what the supervisors of a run printed once as many as started have."""
    path = file.folder / RunFile.SUPERVISORS
    for _ in range(500):
        if path.is_file() and len(lines := path.read_text(encoding="utf-8").splitlines()) >= count:
            return [line.split(" ", 2) for line in lines]
        Event().wait(0.01)
    pytest.fail("A supervisor never printed")


# --- [TESTS] ----------------------------------------------------------------------------

# --- [MACHINES]


@pytest.mark.skipif(sys.platform == "win32", reason="POSIX shell")
def test_a_queue_starts_on_every_machine_that_can_be_reached(supervisor: HostCommands, make_job: partial[Job], make_queue: partial[RenderQueue], tmp_path: Path) -> None:
    """Each gets the same run over paths with spaces, in the trace and environment of the sender, and one that is away is named with what it said."""
    queue, folder = make_queue(jobs=(make_job(),)), tmp_path / "shared drive"
    target = MachinePool(
        machines=(Machine(), Machine(command=("env", "NAME=render 02", "sh", "-c")), Machine(command=("sh", "-c", "echo no route to host >&2; exit 255"))),
        folder=str(folder),
        settings=RunSettings(retries=1),
    )
    with TracerProvider(shutdown_on_exit=False).get_tracer("suite").start_as_current_span("submit") as span:
        sent = settled(target.submit(queue, supervisor))

    assert sent.away == ("sh -c 'echo no route to host >&2; exit 255': no route to host · exit status 255",)
    assert sent.queue is not None
    assert (sent.queue.path.parent, settled(sent.queue.inventory.read()), settled(sent.queue.progress.read()).machines) == (folder, queue, {})
    assert msgspec.json.decode(msgspec.json.encode(sent), type=Submission) == sent
    printed = _printed(sent.queue, 2)
    assert {msgspec.json.decode(base64.b64decode(record), type=Run) for record, _, _ in printed} == {Run(queue=sent.file, settings=target.settings)}
    assert {trace.split("-")[1] for _, trace, _ in printed} == {f"{span.get_span_context().trace_id:032x}"}
    assert sorted(rest for _, _, rest in printed) == ["/show/color config.ocio None", "/show/color config.ocio render 02"]


def test_a_resumed_run_goes_on_in_the_trace_that_submitted_it(supervisor: HostCommands, make_job: partial[Job], make_queue: partial[RenderQueue]) -> None:
    """Whoever resumes it links to that trace, so a render is one trace however often it stopped."""
    tracer, pool = TracerProvider(shutdown_on_exit=False).get_tracer("suite"), MachinePool()
    with tracer.start_as_current_span("submit") as submitted:
        sent = settled(pool.submit(make_queue(jobs=(make_job(),)), supervisor))
    assert sent.queue is not None
    with tracer.start_as_current_span("resume") as resumed:
        settled(pool.resume(sent.queue, supervisor))
    first = submitted.get_span_context()
    assert isinstance(resumed, ReadableSpan)
    assert [link.context.span_id for link in resumed.links] == [first.span_id]
    assert {trace.split("-")[1] for _, trace, _ in _printed(sent.queue, 2)} == {f"{first.trace_id:032x}"}


@pytest.mark.skipif(sys.platform == "win32", reason="POSIX shell")
def test_a_queue_no_machine_can_start_is_refused(supervisor: HostCommands, make_job: partial[Job], make_queue: partial[RenderQueue], tmp_path: Path) -> None:
    """A machine that does not see the queue's folder says so in place of rendering elsewhere."""
    blind = Machine(command=("sh", "-c", 'cd() { echo "$1 is not mounted"; return 2; }; eval "$0"'))
    fault, *extra = refused(MachinePool(machines=(blind,), folder=str(tmp_path)).submit(make_queue(jobs=(make_job(),)), supervisor), Reason.FAILED, cause=subprocess.CalledProcessError)
    assert not extra
    assert isinstance(fault.cause, subprocess.CalledProcessError)
    assert (fault.cause.returncode, fault.cause.output.endswith("is not mounted")) == (2, True)


# --- [TARGETS]


def test_renderon_writes_jsonl_lines_for_unit_and_strided_steps(make_job: partial[Job], make_queue: partial[RenderQueue], host: HostCommands) -> None:
    """B-Renderon accepts contiguous ranges, with separate jobs for strided frames."""
    queue = make_queue(
        jobs=(
            make_job(file="/shots/a.blend", scene="Intro", frames=Frames(start=1, end=10, step=1)),
            make_job(file="/shots/b.blend", scene="Main", frames=Frames(start=2, end=6, step=2)),
            make_job(file="/shots/c.blend", scene="Still", frames=Frames(start=4, end=9, step=0)),
        )
    )
    sent = settled(Renderon(blender="Blender5").submit(queue, host))
    assert sent.queue is None
    rows = msgspec.json.Decoder(dict[str, str | list[str]]).decode_lines(Path(sent.file).read_bytes())
    assert all(row["tag_blender"] == "Blender5" and row["modo"] == "Animation" and row["propiedades_argumentar"] == ["escena"] for row in rows)
    assert [(row["ruta_blend"], row["nombre_blend"], row["escena"], row["inicio"], row["fin"]) for row in rows] == [
        ("/shots", "a.blend", "Intro", "1", "10"),
        *(("/shots", "b.blend", "Main", str(frame), str(frame)) for frame in range(2, 7, 2)),
        ("/shots", "c.blend", "Still", "4", "4"),
    ]


def test_renderon_refuses_what_it_cannot_render_and_accumulates_the_reasons(make_job: partial[Job], make_queue: partial[RenderQueue], host: HostCommands) -> None:
    """Renderon refuses queues with prerequisites, negative start frames or tiles, reports all together and writes nothing."""
    queue = make_queue(jobs=(make_job(frames=Frames(start=-5, end=-1, step=1)), make_job(prerequisites=(0,)), make_job(tile=512)))
    faults = refused(Renderon().submit(queue, host), Reason.OUTSIDE)
    assert [fault.member for fault in faults] == ["jobs without prerequisites", "nonnegative absolute frames", "JobFile target for extension rendering"]
    assert not host.files.path(queue.stem, RunFile.RENDERON).exists()


def test_renderon_launches_detached_supervisor_when_executable_is_set(supervisor: HostCommands, make_job: partial[Job], make_queue: partial[RenderQueue], tmp_path: Path) -> None:
    """A configured executable receives a Program pointing to the written Renderon queue."""
    source = "import sys; open('program', 'w').write(sys.argv[-1])"
    host = msgspec.structs.replace(supervisor, commands={RunCommand.SUPERVISE: ("-c", source)})
    queue = make_queue(jobs=(make_job(),))
    sent = settled(Renderon(executable="/opt/b-renderon").submit(queue, host))
    program = tmp_path / "program"
    for _ in range(500):
        if program.is_file() and program.stat().st_size:
            break
        Event().wait(0.01)
    log = host.files.queue(queue.stem).log(host.machine)
    assert msgspec.json.decode(base64.b64decode(program.read_bytes()), type=Program) == Program(log=str(log), argv=("/opt/b-renderon", "-sq", sent.file))
    assert log.parent.is_dir()


def test_job_file_writes_into_override_folder_and_logs_command_output(make_job: partial[Job], make_queue: partial[RenderQueue], host: HostCommands, tmp_path: Path) -> None:
    """JobFile writes the queue JSON into its folder override, runs the submission command, and surfaces nonzero exit faults."""
    queue = make_queue(jobs=(make_job(),))
    submit = JobFile(folder=str(tmp_path / "exports"), command=sys.executable, arguments=("-c", "import sys; print(sys.argv[-1])"))
    sent = settled(submit.submit(queue, host))
    assert Path(sent.file).parent == tmp_path / "exports"
    assert sent.queue is not None
    assert settled(sent.queue.read()) == (queue, Progress())
    assert sent.file in host.files.queue(queue.stem).log(host.machine).read_text(encoding="utf-8")

    reject = msgspec.structs.replace(submit, arguments=("-c", "import sys; sys.exit(7)"))
    fault = refused(reject.submit(queue, host), Reason.FAILED, cause=subprocess.CalledProcessError)[0]
    assert isinstance(fault.cause, subprocess.CalledProcessError)
    assert fault.cause.returncode == 7


# --- [PROCESSES]


def test_worker_inherits_the_active_span_and_caller_environment() -> None:
    """A program started inside a trace reads its parent and the caller's variables, the live trace outranking a stale one."""
    tracer = TracerProvider(shutdown_on_exit=False).get_tracer("render")
    program = (sys.executable, "-c", "import os; print(os.environ['TRACEPARENT'], os.environ['OCIO'])")
    with tracer.start_as_current_span("submit") as span:
        context = span.get_span_context()
        child = settled(spawn(program, environment={"TRACEPARENT": "stale", "OCIO": "studio.ocio"}))
    printed, _ = child.communicate(timeout=10)
    assert printed.decode().split() == [f"00-{context.trace_id:032x}-{context.span_id:016x}-{context.trace_flags:02x}", "studio.ocio"]


def test_host_run_maps_unwritable_log_missing_binary_and_bounded_tail(host: HostCommands, tmp_path: Path) -> None:
    """`HostCommands.run` returns UNWRITABLE on log OSError, FAILED on missing binary, and keeps only the last 20 output lines on nonzero exit."""

    def broken_log(_path: Path) -> logging.Handler:
        raise PermissionError("read-only logs")

    unwritable_host = msgspec.structs.replace(host, logs=broken_log)
    log = tmp_path / "render.log"
    assert len(refused(unwritable_host.run(log, (sys.executable, "-c", "pass")), Reason.UNWRITABLE, cause=PermissionError)) == 1

    assert len(refused(host.run(log, (str(tmp_path / "no-such-binary"),)), Reason.FAILED, cause=FileNotFoundError)) == 1

    noisy = "import sys\nfor i in range(30):\n    print(f'line-{i}')\nsys.exit(3)\n"
    fault, *extra = refused(host.run(log, (sys.executable, "-c", noisy)), Reason.FAILED, cause=subprocess.CalledProcessError)
    assert not extra
    assert isinstance(fault.cause, subprocess.CalledProcessError)
    assert fault.cause.returncode == 3
    assert fault.cause.output.splitlines() == [f"line-{i}" for i in range(10, 30)]
