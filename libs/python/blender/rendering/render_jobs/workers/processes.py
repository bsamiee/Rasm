"""Programs run beside this one: launch under the current trace, live output, and an end that reaches their children."""

from collections import deque
from collections.abc import Callable, Iterable, Iterator, Mapping
from contextlib import ExitStack, nullcontext
import contextvars
from functools import partial
from io import DEFAULT_BUFFER_SIZE
import math
import os
from pathlib import Path
import re
import shlex
import signal
import subprocess
import sys
import threading
from time import monotonic
from typing import Final, IO

from expression import Error
from expression.extra.result import catch
from opentelemetry import propagate

from rasm.records.faults import Fault, Faults, Outcome, Reason
from rasm.render_jobs.errors import JobReason

# --- [VALUES] ---------------------------------------------------------------------------

UNNAMED: Final = re.compile(r"[^A-Z0-9_]|^(?=[0-9]|$)")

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
        detached: Outlives this process, with no input and nothing reading its output.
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
            return subprocess.Popen(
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

    return catch(started, exception=OSError)().map_error(partial(Fault.of, Reason.FAILED, shlex.join(argv)))


def reap[T](value: T, process: subprocess.Popen[bytes], /) -> T:
    """Reaps a detached child on a daemon thread so dropping its handle leaks neither warning nor zombie, returning `value`."""
    threading.Thread(target=process.wait, daemon=True).start()
    return value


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
    relay: Callable[[Iterable[bytes]], Iterable[str]],
    *,
    owned: bool,
    stopped: threading.Event | None = None,
) -> Outcome[T]:
    """Runs `work` beside a child while `relay` reads its output, then ends the child.

    Args:
        argv: Command line of the child.
        child: Program `spawn` started.
        work: Work done beside it.
        relay: Takes its lines and yields those to keep.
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
                if not (owned and signal_group(child.pid, force=True)):
                    child.kill()
                return

    with child, ExitStack() as scope:
        relaying.start()
        scope.callback(released)
        if stopped is not None:
            threading.Thread(target=ended, args=(stopped,), daemon=True).start()
        answer = work(child)
        code = child.poll() if answer.is_error() else child.wait()
    match code:
        case int() if code != 0 and not (stopped is not None and stopped.is_set()):
            return Error(Fault.of(Reason.FAILED, shlex.join(argv), subprocess.CalledProcessError(code, argv, "\n".join(tail))))
        case _ if stopped is not None and stopped.is_set() and (code != 0 or answer.is_error()):
            return Error(Fault.of(JobReason.CANCELLED, shlex.join(argv)))
        case _:
            return answer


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

    def ended(*, force: bool) -> bool:
        group = owned and signal_group(child.pid, force=force)
        if child.poll() is None and not group:
            catch(child.kill if force else child.terminate, exception=OSError)()
        return catch(child.wait, exception=subprocess.TimeoutExpired)(timeout=grace).is_ok()

    if child.stdin is not None:
        catch(child.stdin.close, exception=OSError)()
    if not ended(force=False):
        return ended(force=True)
    if owned:
        signal_group(child.pid, force=True)
    return True


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["reap", "spawn", "terminate_child"]
