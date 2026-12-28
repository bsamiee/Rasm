"""Exceptions nobody caught, as entries of a log."""

from collections.abc import Callable, Generator
from contextlib import contextmanager
import logging
import sys
import threading
import traceback

from opentelemetry.semconv.attributes.otel_attributes import OTEL_EVENT_NAME
from structlog.stdlib import BoundLogger

# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def unhandled(log: BoundLogger, /, *packages: str) -> Generator[None]:
    """Logs each `Exception` that ends the process or a thread, is left unraisable, or leaves the scope, then passes it on.

    Entries hold the exception's message as body, its type name as `otel.event.name`, and its exception attributes.
    An exception ending the process or leaving the scope logs at `CRITICAL`, one ending a thread or left unraisable at `ERROR`.
    With `packages`, an exception logs only where a frame of its traceback runs a module under one of them.
    Each hook calls the hook held before it, so the host prints what it printed.
    Leaving puts a held hook back, or, where another owner has installed a hook over this one, leaves this one passing every exception on unlogged.
    """
    roots, prefixes = frozenset(packages), tuple(f"{package}." for package in packages)
    recording = True

    def owned(error: Exception, /) -> bool:
        modules = (frame.f_globals.get("__name__") for frame, _ in traceback.walk_tb(error.__traceback__))
        return any(isinstance(module, str) and (module in roots or module.startswith(prefixes)) for module in modules)

    def recorded(level: int, value: BaseException | None, /) -> None:
        match value:
            case Exception() if recording and (not packages or owned(value)):
                log.log(level, exc_info=value, **{OTEL_EVENT_NAME: type(value).__name__})
            case _:
                pass

    def chained[**P](hook: Callable[P, object], level: int, failed: Callable[P, BaseException | None], /) -> Callable[P, None]:
        def raised(*args: P.args, **kwargs: P.kwargs) -> None:
            try:
                recorded(level, failed(*args, **kwargs))
            finally:
                hook(*args, **kwargs)

        return raised

    held = (sys.excepthook, threading.excepthook, sys.unraisablehook)
    sys.excepthook, threading.excepthook, sys.unraisablehook = installed = (
        chained(held[0], logging.CRITICAL, lambda _kind, value, _frames: value),
        chained(held[1], logging.ERROR, lambda arguments: arguments.exc_value),
        chained(held[2], logging.ERROR, lambda arguments: arguments.exc_value),
    )
    try:
        yield
    except BaseException as error:
        recorded(logging.CRITICAL, error)
        raise
    finally:
        recording = False
        if sys.excepthook is installed[0]:
            sys.excepthook = held[0]
        if threading.excepthook is installed[1]:
            threading.excepthook = held[1]
        if sys.unraisablehook is installed[2]:
            sys.unraisablehook = held[2]


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
