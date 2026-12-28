"""System sleep inhibition and power control for render jobs."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial
import shlex
import subprocess
import sys

from expression import Error, Ok
from expression.extra.result import catch
from wakepy import keep

from rasm.records.faults import combined, Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def awake[T](operation: Callable[[], Outcome[T]], /) -> Outcome[T]:
    """Runs operation while wakepy's `keep.running` mode holds off system sleep, the display free to sleep, a mode failing to activate running nothing."""
    with ExitStack() as stack:
        mode = stack.enter_context(keep.running(on_fail="pass"))
        unheld = partial(Fault.of, Reason.FAILED, mode.result.mode_name if mode.result.method is None else mode.result.method.name)
        answer = operation() if mode.active else Error(unheld(mode.result.get_failure_text(style="inline")))
        release = stack.pop_all().close
    return combined(answer, catch(release, exception=RuntimeError)().map_error(unheld)).map(lambda first, _: first)


def shutdown() -> Outcome[None]:
    """Requests machine shutdown after the supervisor's cancellation window closes."""
    argv = ("shutdown", "/s", "/t", "0") if sys.platform == "win32" else ("osascript", "-e", 'tell application "System Events" to shut down') if sys.platform == "darwin" else ("shutdown", "-h", "now")
    try:
        subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, check=True)
    except (OSError, subprocess.CalledProcessError) as error:
        return Error(Fault.of(Reason.FAILED, shlex.join(argv), error))
    return Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["awake", "shutdown"]
