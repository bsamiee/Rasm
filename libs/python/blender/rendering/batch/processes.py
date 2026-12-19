"""Background process launch, cancellation, and trace propagation."""

from functools import partial
import os
import re
import shlex
import signal
import subprocess
import sys
import threading
from typing import Final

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


def traced_environment() -> dict[str, str]:
    """Returns a copy of `os.environ` carrying W3C trace context injected via public `opentelemetry.propagate.inject`."""
    carrier: dict[str, str] = {}
    propagate.inject(carrier)
    return {**os.environ, **{env_key(key): value for key, value in carrier.items()}}


def signal_group(pid: int, /, *, force: bool = False) -> bool:
    """Terminates a POSIX session owned by its leader, reporting whether the signal was sent or the process had exited."""
    if sys.platform == "win32":
        return False
    try:
        match os.getsid(pid) == pid:
            case False:
                return False
            case True:
                os.killpg(pid, signal.SIGKILL if force else signal.SIGTERM)
                return True
    except ProcessLookupError:
        return True
    except PermissionError:
        return False


def terminate_child(child: subprocess.Popen[bytes], *, owned: bool, grace: float = 0.25) -> bool:
    """Closes stdin, escalates from terminate to kill, and reports whether the child exited."""

    def ended(*, force: bool) -> bool:
        match child.poll():
            case None:
                match owned and signal_group(child.pid, force=force):
                    case False:
                        stop = child.kill if force else child.terminate
                        catch(stop, exception=OSError)()
                    case True:
                        pass
                return catch(child.wait, exception=subprocess.TimeoutExpired)(timeout=grace).is_ok()
            case _:
                return True

    match child.stdin:
        case pipe if pipe is not None and not pipe.closed:
            catch(pipe.close, exception=OSError)()
    return ended(force=False) or ended(force=True)


def reaped[T](value: T, process: subprocess.Popen[bytes], /) -> T:
    """Reaps a detached child on a daemon thread so dropping its handle leaks neither warning nor zombie, returning `value`."""
    threading.Thread(target=process.wait, daemon=True).start()
    return value


def spawned(argv: tuple[str, ...], *, detached: bool = False, owned: bool = False) -> Outcome[subprocess.Popen[bytes]]:
    """Starts process with the current trace context in its environment, its output on a pipe its parent reads to the end, or detached in its own session.

    A detached process is a command of the host that records for itself under the trace it continues, so its standard streams hold nothing and go nowhere.

    Returns:
        Ok(process handle for `poll`), `FAILED` fault for a refused launch.
    """
    flags = subprocess.CREATE_NEW_PROCESS_GROUP | subprocess.DETACHED_PROCESS if detached and sys.platform == "win32" else 0
    environment = traced_environment()

    @catch(exception=OSError)
    def started() -> subprocess.Popen[bytes]:
        return subprocess.Popen(
            argv,
            stdin=subprocess.PIPE if owned else subprocess.DEVNULL,
            stdout=subprocess.DEVNULL if detached else subprocess.PIPE,
            stderr=subprocess.STDOUT,
            env=environment,
            start_new_session=detached or owned,
            creationflags=flags,
        )

    return started().map_error(partial(Fault.of, Reason.FAILED, shlex.join(argv)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["reaped", "signal_group", "spawned", "terminate_child", "traced_environment"]
