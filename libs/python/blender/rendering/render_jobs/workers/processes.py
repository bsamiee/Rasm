"""Programs run beside this one, here or on another machine: launch under the current trace, files sent and results brought back, and an end that reaches their children."""

from collections import deque
from collections.abc import Callable, Iterable, Iterator, Mapping
from contextlib import ExitStack, nullcontext
import contextvars
from functools import partial
from gzip import GzipFile
from io import BytesIO, DEFAULT_BUFFER_SIZE
import math
import os
from pathlib import Path, PurePosixPath
import re
import shlex
import signal
import subprocess
import sys
import tarfile
from tempfile import TemporaryDirectory
import threading
from time import monotonic
from typing import Final, IO
import zlib

from expression import Error
from expression.collections import seq
from expression.extra.result import catch
from opentelemetry import propagate

from rasm.records.faults import completed, Fault, Faults, Outcome, Reason
from rasm.render_jobs.errors import JobReason

# --- [VALUES] ---------------------------------------------------------------------------

UNNAMED: Final = re.compile(r"[^A-Z0-9_]|^(?=[0-9]|$)")

DONE: Final = ".done"
SCRIPT: Final = f"""set -e; job=$(mktemp -d); trap 'rm -rf "$job"' EXIT; trap 'exit 1' HUP INT TERM; cd "$job"; tar -xzf -; : >{DONE}; tar -czf - {DONE}
{{{{ set +e; {{program}} </dev/null; echo $? >.status; }}}} | while IFS= read -r line; do
if [ -e "$line" ]; then tar -czf - -- "$line" {DONE}; else printf '%s\\n' "$line" >&2; fi
done; exit "$(cat .status)\""""

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LAUNCH]


def trace_variables() -> dict[str, str]:
    """Returns the current trace context as the environment variables a child program reads it from."""
    carrier: dict[str, str] = {}
    propagate.inject(carrier)
    return {UNNAMED.sub("_", key.upper()): value for key, value in carrier.items()}


def shell_line(program: tuple[str, ...], environment: Mapping[str, str], /) -> str:
    """Spells a program for a POSIX shell on another machine, which inherits none of this one's variables."""
    return shlex.join(("env", *(f"{key}={value}" for key, value in {**environment, **trace_variables()}.items()), *program))


def spawn(
    argv: tuple[str, ...],
    *,
    detached: bool = False,
    owned: bool = False,
    directory: Path | None = None,
    environment: Mapping[str, str] | None = None,
    output: Path | None = None,
    stderr: int = subprocess.STDOUT,
) -> Outcome[subprocess.Popen[bytes]]:
    """Starts a program in the current trace.

    Args:
        argv: Command line.
        detached: Outlives this process, with no input and nothing reading its output. A thread waits for its end, so dropping the child leaves no zombie.
        owned: Leads a session of its own and reads standard input, which closes with this process.
        directory: Folder it starts in, this process's own when absent.
        environment: Variables laid over this process's own.
        output: File its output is added to. Without one, a detached program's is dropped and any other's is read from the child.
        stderr: Stream of `subprocess` its errors go to, its output by default.

    Returns:
        The running child, or a `FAILED` fault for a program that cannot start.
    """
    flags = subprocess.CREATE_NEW_PROCESS_GROUP | subprocess.DETACHED_PROCESS if detached and sys.platform == "win32" else 0

    def started() -> subprocess.Popen[bytes]:
        with nullcontext(subprocess.DEVNULL if detached else subprocess.PIPE) if output is None else output.open("ab") as stdout:
            child = subprocess.Popen(
                argv,
                bufsize=0,
                stdin=subprocess.PIPE if owned else subprocess.DEVNULL,
                stdout=stdout,
                stderr=stderr,
                cwd=directory,
                env={**os.environ, **(environment or {}), **trace_variables()},
                start_new_session=detached or owned,
                creationflags=flags,
            )
        if detached:
            threading.Thread(target=child.wait, daemon=True).start()
        return child

    return catch(started, exception=OSError)().map_error(partial(Fault.of, Reason.FAILED, shlex.join(argv)))


# --- [OUTPUT]


def output_lines(stream: IO[bytes], finished: threading.Event, /) -> Iterator[bytes]:
    """Reads live lines and drains ready bytes after the owning child exits, even when another process inherits the pipe."""
    descriptor = stream.fileno()
    os.set_blocking(descriptor, False)
    pending = bytearray()
    deadline = math.inf
    while monotonic() < deadline:
        try:
            chunk = os.read(descriptor, DEFAULT_BUFFER_SIZE)
        except BlockingIOError:
            if deadline < math.inf:
                break
            if finished.wait(0.05):
                deadline = monotonic() + 0.25
            continue
        if not chunk:
            break
        *lines, rest = (bytes(pending) + chunk).split(b"\n")
        yield from lines
        pending = bytearray(rest)
        if finished.is_set():
            deadline = min(deadline, monotonic() + 0.25)
    if pending:
        yield bytes(pending)


def text_lines(lines: Iterable[bytes], /) -> Iterator[str]:
    """Reads output as text, a byte that is no UTF-8 replaced."""
    return (line.decode(errors="replace").rstrip() for line in lines)


def attended[T](
    argv: tuple[str, ...],
    child: subprocess.Popen[bytes],
    work: Callable[[subprocess.Popen[bytes]], Outcome[T]],
    relay: Callable[[Iterable[bytes]], Iterable[str]] = text_lines,
    *,
    owned: bool,
    stopped: threading.Event | None = None,
) -> Outcome[T]:
    """Runs `work` beside a child while `relay` reads its output, then ends the child.

    Args:
        argv: Command line of the child.
        child: Program `spawn` started.
        work: Work done beside it.
        relay: Takes its lines and yields those to keep, all of them unless told otherwise.
        owned: Whether the child leads a session of its own, which ends with it.
        stopped: Ends the child once set, whatever `work` waits for.

    Returns:
        What `work` answered, a `CANCELLED` fault once `stopped` ended the child, or a `FAILED` fault holding the exit status and last twenty lines of a child that ended by itself with a failure.
    """
    tail = deque[str](maxlen=20)
    finished = threading.Event()
    stream = child.stderr or child.stdout
    relaying = threading.Thread(target=contextvars.copy_context().run, args=(tail.extend, relay(output_lines(stream, finished) if stream is not None else ())), daemon=True)

    def released() -> None:
        try:
            terminate_child(child, owned=owned)
        finally:
            finished.set()
            relaying.join()

    def ended(signal: threading.Event) -> None:
        while not finished.is_set():
            if signal.wait(0.05):
                _end(child, owned=owned)
                return

    with child, ExitStack() as scope:
        relaying.start()
        scope.callback(released)
        if stopped is not None:
            threading.Thread(target=ended, args=(stopped,), daemon=True).start()
        answer = work(child)
        code = child.poll() if answer.is_error() else child.wait()
    if stopped is not None and stopped.is_set() and (code != 0 or answer.is_error()):
        return Error(Fault.of(JobReason.CANCELLED, shlex.join(argv)))
    return answer if code is None or code == 0 else Error(Fault.of(Reason.FAILED, shlex.join(argv), subprocess.CalledProcessError(code, argv, "\n".join(tail))))


def last_words(faults: Faults, /) -> str:
    """Says why a program failed by the last line it printed and its exit status, or by the faults themselves where it never ran."""
    match faults[0].cause:
        case subprocess.CalledProcessError(returncode=code, output=printed):
            return " · ".join((*str(printed or "").strip().splitlines()[-1:], f"exit status {code}"))
        case _:
            return " ".join(fault.message for fault in faults)


# --- [ENDING]


def signal_group(pid: int, /, *, force: bool = False) -> bool:
    """Terminates a POSIX session owned by its leader, reporting whether the signal was sent or the process had exited."""
    if sys.platform == "win32":
        return False
    try:
        os.killpg(pid, signal.SIGKILL if force else signal.SIGTERM)
    except ProcessLookupError:
        return True
    except PermissionError:
        return False
    else:
        return True


def terminate_child(child: subprocess.Popen[bytes], *, owned: bool, grace: float = 0.25) -> bool:
    """Closes stdin, escalates from terminate to kill, and reports whether the child exited."""
    if child.stdin is not None:
        catch(child.stdin.close, exception=OSError)()
    return _end(child, owned=owned, grace=grace)


def _end(child: subprocess.Popen[bytes], *, owned: bool, grace: float = 0.25) -> bool:
    """Asks a child to end, which lets a shell remove its files, kills one that has not after the grace, and takes what is left of a session it leads."""

    def ended(*, force: bool) -> bool:
        group = owned and signal_group(child.pid, force=force)
        if child.poll() is None and not group:
            catch(child.kill if force else child.terminate, exception=OSError)()
        return catch(child.wait, exception=subprocess.TimeoutExpired)(timeout=grace).is_ok()

    exited = ended(force=False) or ended(force=True)
    if owned:
        signal_group(child.pid, force=True)
    return exited


# --- [FILES]


def run_with_files(
    program: tuple[str, ...],
    files: Mapping[str, bytes | Path],
    received: Callable[[str, Path], Outcome[object]],
    /,
    *,
    command: tuple[str, ...] = (),
    scratch: Path | None = None,
    stopped: threading.Event | None = None,
) -> Outcome[None]:
    """Runs a program in a temporary folder holding `files`, and hands over each result it names as soon as that result has arrived whole.

    The program prints the path of a finished file or folder on a line of its own, relative to the folder it starts in. Every other line it prints is log text.

    Args:
        program: Command line.
        files: Contents, or files and folders of this machine, by their path in the temporary folder.
        received: Takes a result by the name printed and its path here, and moves it to where it stays, as that path is gone once the program ends.
        command: Program that runs a shell line given as its last argument, its standard streams joined to that line (`ssh host`, `docker exec -i box sh -c`), a shell of this machine when empty.
        scratch: Folder of this machine results arrive in, the system's temporary one when absent.
        stopped: Ends the call once set, from any thread. A program on another machine ends as it names its next result.

    Returns:
        Ok once the program has succeeded, the first fault of `received`, a `CANCELLED` fault once `stopped` is set, or a `FAILED` fault holding the exit status and last lines of what the command or the program printed. Results received before a fault stay with the caller.
    """
    argv = (*(command or ("sh", "-c")), SCRIPT.format(program=shell_line(program, {})))

    def exchanged(folder: Path, child: subprocess.Popen[bytes]) -> Outcome[None]:
        try:
            if child.stdin is not None:
                _send(child.stdin, files)
            return completed(_results(child.stdout, folder, received) if child.stdout is not None else ()).map(lambda _: None)
        except (OSError, EOFError, tarfile.TarError, zlib.error) as error:
            if catch(child.wait, exception=subprocess.TimeoutExpired)(timeout=1.0).is_error():
                child.kill()
            return Error(Fault.of(Reason.FAILED, shlex.join(program), error))

    with TemporaryDirectory(dir=scratch) as folder:
        return spawn(argv, owned=True, stderr=subprocess.PIPE).bind(lambda child: attended(argv, child, partial(exchanged, Path(folder)), owned=True, stopped=stopped))


def _send(stream: IO[bytes], files: Mapping[str, bytes | Path], /) -> None:
    """Writes the files as one archive and closes the stream."""

    def add(archive: tarfile.TarFile, name: str, content: bytes | Path) -> None:
        match content:
            case bytes():
                entry = tarfile.TarInfo(name)
                entry.size = len(content)
                archive.addfile(entry, BytesIO(content))
            case Path():
                archive.add(content, arcname=name)

    with stream, tarfile.open(fileobj=stream, mode="w|gz", compresslevel=1) as archive:
        seq.iter(lambda item: add(archive, *item))(files.items())


def _results(stream: IO[bytes], folder: Path, received: Callable[[str, Path], Outcome[object]], /) -> Iterator[Outcome[object]]:
    """Unpacks consecutive archives, handing over what each held once its closing marker has arrived. They travel compressed, as some commands rewrite paths in the text they pass on."""
    with (
        open(stream.fileno(), "rb", buffering=0, closefd=False) as arriving,
        GzipFile(fileobj=arriving) as sent,
        tarfile.open(fileobj=sent, mode="r|", ignore_zeros=True) as archive,  # ruff: ignore[tarfile-ignore-zeros-true]
    ):
        name: str | None = None
        for member in archive:
            match member.name, name:
                case str(held), None if held == DONE:
                    continue
                case str(held), str(finished) if held == DONE:
                    yield received(finished, folder / finished)
                    name = None
                case held, _:
                    archive.extract(member, folder, filter="data")
                    name = name or str(PurePosixPath(held))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["run_with_files", "spawn", "terminate_child"]
