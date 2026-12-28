"""Queues sent to machines and other programs, and how programs are launched."""

import base64
from collections.abc import Callable
from pathlib import Path
import subprocess
import sys
from threading import Event

import msgspec
from opentelemetry.sdk.trace import ReadableSpan, TracerProvider
import pytest

from rasm.records.faults import Reason
from rasm.render_jobs.queues.files import QueueFile, RunFile
from rasm.render_jobs.queues.inventory import Frames, RenderQueue
from rasm.render_jobs.queues.progress import Progress
from rasm.render_jobs.workers.commands import HostCommands, Program, RunCommand
from rasm.render_jobs.workers.supervision import Run, RunSettings
from rasm.render_jobs.workers.targets import JobFile, Machine, MachinePool, Renderon, Submission
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _printed(path: Path, count: int) -> list[list[str]]:
    """Reads what supervisors printed, by words, once as many as started have."""
    for _ in range(500):
        if path.is_file() and len(lines := path.read_text(encoding="utf-8").splitlines()) >= count:
            return [line.split(" ", 2) for line in lines]
        Event().wait(0.01)
    pytest.fail("A supervisor never printed")


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def supervisor(host: HostCommands) -> HostCommands:
    """Starts supervisors that print the record they were given and what they inherit."""
    source = "import os, sys; print(sys.argv[-1], os.environ.get('TRACEPARENT'), os.environ.get('OCIO'), os.environ.get('NAME'))"
    return msgspec.structs.replace(host, commands={RunCommand.SUPERVISE: ("-c", source)}, environment={"OCIO": "/show/color config.ocio"})


# --- [TESTS] ----------------------------------------------------------------------------

# --- [MACHINES]


@pytest.mark.skipif(sys.platform == "win32", reason="POSIX shell")
def test_a_queue_starts_on_every_machine_that_can_be_reached(supervisor: HostCommands, make_queue: Callable[..., RenderQueue], tmp_path: Path) -> None:
    """Each gets the same run over paths with spaces, in the trace and environment of the sender, and one that is away is named with what it said."""
    queue, folder = make_queue(), tmp_path / "shared drive"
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
    printed = _printed(sent.queue.folder / RunFile.SUPERVISORS, 2)
    assert {msgspec.json.decode(base64.b64decode(record), type=Run) for record, _, _ in printed} == {Run(queue=sent.file, settings=target.settings)}
    assert {trace.split("-")[1] for _, trace, _ in printed} == {f"{span.get_span_context().trace_id:032x}"}
    assert sorted(rest for _, _, rest in printed) == ["/show/color config.ocio None", "/show/color config.ocio render 02"]


def test_a_resumed_run_goes_on_in_the_trace_that_submitted_it(supervisor: HostCommands, make_queue: Callable[..., RenderQueue]) -> None:
    """Whoever resumes it links to that trace, so a render is one trace however often it stopped."""
    tracer, pool = TracerProvider(shutdown_on_exit=False).get_tracer("suite"), MachinePool()
    with tracer.start_as_current_span("submit") as submitted:
        sent = settled(pool.submit(make_queue(), supervisor))
    assert sent.queue is not None
    with tracer.start_as_current_span("resume") as resumed:
        settled(pool.resume(sent.queue, supervisor))
    first = submitted.get_span_context()
    assert isinstance(resumed, ReadableSpan)
    assert [link.context.span_id for link in resumed.links] == [first.span_id]
    assert {trace.split("-")[1] for _, trace, _ in _printed(sent.queue.folder / RunFile.SUPERVISORS, 2)} == {f"{first.trace_id:032x}"}


@pytest.mark.skipif(sys.platform == "win32", reason="POSIX shell")
def test_a_queue_no_machine_can_start_is_refused(supervisor: HostCommands, tmp_path: Path) -> None:
    """A machine that does not see the queue's folder says so in place of rendering elsewhere."""
    away = QueueFile(path=tmp_path / "shared/queue.json")
    (fault,) = refused(MachinePool(machines=(Machine(command=("sh", "-c")),)).start(away, supervisor), Reason.FAILED, cause=subprocess.CalledProcessError)
    assert isinstance(fault.cause, subprocess.CalledProcessError)
    assert str(away.folder) in fault.cause.output


# --- [PROGRAMS]


def test_renderon_is_started_on_one_line_for_each_range_it_can_render(make_queue: Callable[..., RenderQueue], host: HostCommands, tmp_path: Path) -> None:
    """B-Renderon reads JSON lines of contiguous ranges, so strided frames each take a line, and its queue follows `-sq`."""
    queue = make_queue(
        {"file": "/shots/a.blend", "scene": "Intro", "frames": Frames(start=1, end=10, step=1)},
        {"file": "/shots/b.blend", "scene": "Main", "frames": Frames(start=2, end=6, step=2)},
        {"file": "/shots/c.blend", "scene": "Still", "frames": Frames(start=4, end=9, step=0)},
    )
    starting = msgspec.structs.replace(host, commands={RunCommand.SUPERVISE: ("-c", "import sys; print(sys.argv[-1], file=open('program', 'w'))")})
    sent = settled(Renderon(executable="/opt/b-renderon", blender="Blender5").submit(queue, starting))
    assert sent.queue is None
    rows = msgspec.json.Decoder(dict[str, str | list[str]]).decode_lines(Path(sent.file).read_bytes())
    assert all(row["tag_blender"] == "Blender5" and row["modo"] == "Animation" and row["propiedades_argumentar"] == ["escena"] for row in rows)
    assert [(row["ruta_blend"], row["nombre_blend"], row["escena"], row["inicio"], row["fin"]) for row in rows] == [
        ("/shots", "a.blend", "Intro", "1", "10"),
        *(("/shots", "b.blend", "Main", str(frame), str(frame)) for frame in (2, 4, 6)),
        ("/shots", "c.blend", "Still", "4", "4"),
    ]
    ((record,),) = _printed(tmp_path / "program", 1)
    log = host.files.queue(queue.stem).log(host.machine)
    assert msgspec.json.decode(base64.b64decode(record), type=Program) == Program(log=str(log), argv=("/opt/b-renderon", "-sq", sent.file))
    assert log.parent.is_dir()


def test_renderon_refuses_what_it_cannot_render(make_queue: Callable[..., RenderQueue], host: HostCommands) -> None:
    """Prerequisites, negative frames and tiles are reported together, and nothing is written."""
    queue = make_queue({"frames": Frames(start=-5, end=-1, step=1)}, {"prerequisites": (0,)}, {"tile": 512})
    assert len(refused(Renderon().submit(queue, host), Reason.OUTSIDE)) == 3
    assert not host.files.path(queue.stem, RunFile.RENDERON).exists()


def test_a_job_file_goes_to_a_command_whose_output_is_logged(make_queue: Callable[..., RenderQueue], host: HostCommands, tmp_path: Path) -> None:
    """A farm's submitter reads the queue in the folder it watches."""
    queue = make_queue()
    sent = settled(JobFile(folder=str(tmp_path / "exports"), command=sys.executable, arguments=("-c", "import sys; print(sys.argv[-1])")).submit(queue, host))
    assert Path(sent.file).parent == tmp_path / "exports"
    assert sent.queue is not None
    assert settled(sent.queue.read()) == (queue, Progress())
    assert sent.file in host.files.queue(queue.stem).log(host.machine).read_text(encoding="utf-8")


def test_a_program_that_cannot_run_or_be_logged_is_a_fault(host: HostCommands, tmp_path: Path) -> None:
    """A folder that is gone and a renderer that is not installed say so."""
    refused(host.run(tmp_path / "gone/render.log", (sys.executable, "-c", "pass")), Reason.UNWRITABLE, cause=FileNotFoundError)
    refused(host.run(tmp_path / "render.log", (str(tmp_path / "blender"),)), Reason.FAILED, cause=FileNotFoundError)
