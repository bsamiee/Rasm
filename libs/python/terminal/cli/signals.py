"""Signals that ask a program to stop, each ending its work the way Ctrl-C does."""

from collections.abc import Generator
from contextlib import contextmanager, ExitStack
import os
import signal
import sys
import threading
from types import FrameType
from typing import Final

# --- [VALUES] ---------------------------------------------------------------------------

_REQUESTS: Final = (signal.SIGTERM, signal.SIGBREAK if sys.platform == "win32" else signal.SIGHUP)

# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def interrupted_by_signals() -> Generator[list[signal.Signals]]:
    """Ends the work inside at the first signal asking the program to stop.

    The signal arrives as an interrupt from the keyboard does: a `KeyboardInterrupt` in plain code and a cancellation in an event loop, so whatever the work holds is released.
    Later ones are ignored, as schedulers repeat theirs while the work cleans up. A signal the host handles or ignores stays so, and only the main thread receives any.

    Yields:
        The signal that ended the work, once one did.
    """
    received: list[signal.Signals] = []
    owner = os.getpid()

    def stop(number: int, frame: FrameType | None, /) -> None:
        if os.getpid() != owner:
            signal.signal(number, signal.SIG_DFL)
            signal.raise_signal(number)
        elif not received:
            received.append(signal.Signals(number))
            interrupt = signal.getsignal(signal.SIGINT)
            (interrupt if callable(interrupt) else signal.default_int_handler)(signal.SIGINT, frame)

    with ExitStack() as stack:
        for number in _REQUESTS if threading.current_thread() is threading.main_thread() else ():
            if signal.getsignal(number) is signal.SIG_DFL:
                stack.callback(signal.signal, number, signal.SIG_DFL)
                signal.signal(number, stop)
        yield received


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
