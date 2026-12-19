"""Background process launch, cancellation, and trace propagation."""

from collections.abc import Iterator, Mapping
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

from expression.extra.result import catch
from opentelemetry import propagate

from rasm.records.faults import Fault, Outcome, Reason

# --- [CONSTANTS] ------------------------------------------------------------------------

ENV_KEY: Final = re.compile(r"[^A-Za-z0-9_]")

# --- [OPERATIONS] -----------------------------------------------------------------------


def env_key(key: str) -> str:
    """Normalizes a W3C propagation header name to an uppercase POSIX environment variable name."""
    normalized = ENV_KEY.sub("_", key).upper()
    return f"_{normalized}" if not normalized or normalized[0].isdigit() else normalized


def traced_environment(environment: Mapping[str, str] | None = None) -> dict[str, str]:
    """Returns a copy of `os.environ` carrying W3C trace context injected via public `opentelemetry.propagate.inject`."""
    carrier: dict[str, str] = {}
    propagate.inject(carrier)
    return {**os.environ, **(environment or {}), **{env_key(key): value for key, value in carrier.items()}}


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
        first, delimiter, tail = chunk.partition(b"\n")
        pending.extend(first)
        if delimiter:
            yield bytes(pending)
            *lines, suffix = tail.split(b"\n")
            yield from lines
            pending = bytearray(suffix)
        if finished.is_set():
            deadline = min(deadline, monotonic() + 0.25)
    if pending:
        yield bytes(pending)


def reaped[T](value: T, process: subprocess.Popen[bytes], /) -> T:
    """Reaps a detached child on a daemon thread so dropping its handle leaks neither warning nor zombie, returning `value`."""
    threading.Thread(target=process.wait, daemon=True).start()
    return value


def spawned(argv: tuple[str, ...], *, detached: bool = False, owned: bool = False, directory: Path | None = None, environment: Mapping[str, str] | None = None) -> Outcome[subprocess.Popen[bytes]]:
    """Starts process with the current trace context in its environment, its output on a pipe its parent reads to the end, or detached in its own session.

    A detached process is a command of the host that records for itself under the trace it continues, so its standard streams hold nothing and go nowhere.

    Returns:
        Ok(process handle for `poll`), `FAILED` fault for a refused launch.
    """
    flags = subprocess.CREATE_NEW_PROCESS_GROUP | subprocess.DETACHED_PROCESS if detached and sys.platform == "win32" else 0
    child_environment = traced_environment(environment)

    @catch(exception=OSError)
    def started() -> subprocess.Popen[bytes]:
        return subprocess.Popen(
            argv,
            stdin=subprocess.PIPE if owned else subprocess.DEVNULL,
            stdout=subprocess.DEVNULL if detached else subprocess.PIPE,
            stderr=subprocess.STDOUT,
            cwd=directory,
            env=child_environment,
            start_new_session=detached or owned,
            creationflags=flags,
        )

    return started().map_error(partial(Fault.of, Reason.FAILED, shlex.join(argv)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["output_lines", "reaped", "signal_group", "spawned", "terminate_child", "traced_environment"]
