"""Signals that ask a program to stop, each ending its work the way Ctrl-C does."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
import os
import signal
import sys
import threading
from types import FrameType
from typing import Final

# --- [VALUES] ---------------------------------------------------------------------------

_REQUESTS: Final = (signal.SIGTERM, signal.SIGBREAK if sys.platform == "win32" else signal.SIGHUP)

# --- [TYPES] ----------------------------------------------------------------------------


class StopRequests:
    """Requests to stop the program, the first of which ends its work the way Ctrl-C does."""

    __slots__ = ("_hold", "received")

    def __init__(self) -> None:
        self.received: signal.Signals | None = None
        self._hold: Callable[[int, FrameType | None], None] | None = None

    def receive(self, number: signal.Signals, frame: FrameType | None, /) -> None:
        """Interrupts the work at the first request, and ignores each later one, as schedulers repeat theirs while the work cleans up."""
        if self.received is None:
            self.received = number
            (self._hold or _interruption())(signal.SIGINT, frame)

    @contextmanager
    def held(self, blocked: Callable[[], bool], /) -> Generator[None]:
        """Keeps a step whole. A request or Ctrl-C that arrives meanwhile interrupts the work right after it.

        Args:
            blocked: Whether the step waits for another program, which can last for ever, so a request interrupts it at once.
        """
        if threading.current_thread() is not threading.main_thread():
            yield
            return
        keyboard = signal.getsignal(signal.SIGINT)
        waiting: list[FrameType | None] = []

        def hold(number: int, frame: FrameType | None, /) -> None:
            if blocked():
                signal.default_int_handler(number, frame)
            waiting.append(frame)

        try:
            self._hold = hold
            if callable(keyboard):
                signal.signal(signal.SIGINT, hold)
            yield
        finally:
            self._hold = None
            if callable(keyboard):
                signal.signal(signal.SIGINT, keyboard)
            if waiting:
                _interruption()(signal.SIGINT, waiting[0])


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def interrupted_by_signals() -> Generator[StopRequests]:
    """Ends the work inside at the first signal asking the program to stop.

    The signal arrives as an interrupt from the keyboard does: a `KeyboardInterrupt` in plain code and a cancellation in an event loop, so whatever the work holds is released.
    A signal the host handles or ignores stays so, and only the main thread receives any.

    Yields:
        The requests received, and the way to keep a step whole while one arrives.
    """
    requests, owner = StopRequests(), os.getpid()

    def stop(number: int, frame: FrameType | None, /) -> None:
        if os.getpid() != owner:
            signal.signal(number, signal.SIG_DFL)
            signal.raise_signal(number)
        requests.receive(signal.Signals(number), frame)

    with ExitStack() as stack:
        for number in _REQUESTS if threading.current_thread() is threading.main_thread() else ():
            if signal.getsignal(number) is signal.SIG_DFL:
                stack.callback(signal.signal, number, signal.SIG_DFL)
                signal.signal(number, stop)
        yield requests


def _interruption() -> Callable[[int, FrameType | None], object]:
    """Returns what Ctrl-C does now, an event loop's own handling included, else what it does in a program that handles nothing."""
    keyboard = signal.getsignal(signal.SIGINT)
    return keyboard if callable(keyboard) else signal.default_int_handler


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
