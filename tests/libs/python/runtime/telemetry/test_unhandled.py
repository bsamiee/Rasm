"""Exceptions reaching the process hooks or leaving the scope of `telemetry.unhandled`: their records, the package filter, the hooks held before, and the hooks restored after."""

from contextlib import ExitStack
import functools
import gc
import io
import sys
import threading

from expression.collections import seq
import msgspec
import pytest
from structlog.stdlib import BoundLogger

from rasm.telemetry import unhandled

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("isolated_telemetry")
_JSON = msgspec.json.Decoder(dict[str, object])

# --- [OPERATIONS] -----------------------------------------------------------------------


def _raised(error: BaseException, /) -> BaseException:
    with pytest.raises(type(error)) as caught:
        raise error
    return caught.value


class _Collected:
    """Object whose finalizer raises, so the interpreter hands its exception to `sys.unraisablehook`."""

    def __del__(self) -> None:
        raise ValueError("finalizer failed")


@pytest.mark.parametrize(
    "error,packages,depth,expected",
    [
        (KeyError("frames"), (), 1, [("FATAL", "'frames'", "KeyError", "KeyError")]),
        (KeyboardInterrupt(), (), 1, []),
        (ValueError("frames"), ("tests", "elsewhere"), 1, [("FATAL", "frames", "ValueError", "ValueError")]),
        (ValueError("frames"), ("elsewhere",), 1, []),
        (ValueError("frames"), (), 2, [("FATAL", "frames", "ValueError", "ValueError")]),
    ],
)
def test_process_hook_logs_eligible_exceptions_once(
    log: BoundLogger,
    written: io.StringIO,
    held: list[type[BaseException]],
    monkeypatch: pytest.MonkeyPatch,
    error: BaseException,
    packages: tuple[str, ...],
    depth: int,
    expected: list[tuple[str, str, str, str]],
) -> None:
    """The process hook records eligible exceptions once, filters packages and interrupts, and delegates every exception."""
    monkeypatch.setattr(sys, "excepthook", lambda kind, _value, _frames: held.append(kind))
    with ExitStack() as stack:

        def attach(_: int, /) -> None:
            stack.enter_context(unhandled(log, *packages))

        seq.iter(attach)(range(depth))
        caught = _raised(error)
        sys.excepthook(type(caught), caught, caught.__traceback__)
    assert [
        (line["severity_text"], line["body"], line["event_name"], msgspec.convert(line["attributes"], dict[str, object])["exception.type"])
        for line in map(_JSON.decode, written.getvalue().splitlines())
    ] == expected
    assert held == [type(error)]


def test_an_exception_ending_a_thread_is_one_error_record(log: BoundLogger, written: io.StringIO, held: list[type[BaseException]], monkeypatch: pytest.MonkeyPatch) -> None:
    """An exception ending a thread writes an `ERROR` record and reaches the thread hook held before."""
    monkeypatch.setattr(threading, "excepthook", lambda arguments: held.append(arguments.exc_type))
    with unhandled(log):
        thread = threading.Thread(target=functools.partial(msgspec.json.decode, b"frames"))
        thread.start()
        thread.join()
    assert [(line["severity_text"], line["event_name"]) for line in map(_JSON.decode, written.getvalue().splitlines())] == [("ERROR", "DecodeError")]
    assert held == [msgspec.DecodeError]


def test_an_unraisable_exception_is_one_error_record(log: BoundLogger, written: io.StringIO, held: list[type[BaseException]], monkeypatch: pytest.MonkeyPatch) -> None:
    """An exception a finalizer raises writes an `ERROR` record and reaches the unraisable hook held before."""
    monkeypatch.setattr(sys, "unraisablehook", lambda arguments: held.append(arguments.exc_type))
    with unhandled(log):
        _Collected()
        gc.collect()
    assert [(line["severity_text"], line["body"]) for line in map(_JSON.decode, written.getvalue().splitlines())] == [("ERROR", "finalizer failed")]
    assert held == [ValueError]


def test_an_exception_leaving_the_scope_is_logged_and_raised(log: BoundLogger, written: io.StringIO) -> None:
    """An exception leaving the scope writes a `FATAL` record and propagates unchanged."""
    with pytest.raises(LookupError, match="no frame"), unhandled(log):
        raise LookupError("no frame")
    assert [(line["severity_text"], line["event_name"]) for line in map(_JSON.decode, written.getvalue().splitlines())] == [("FATAL", "LookupError")]


def test_leaving_restores_the_held_hooks(log: BoundLogger, monkeypatch: pytest.MonkeyPatch) -> None:
    """Scope exit puts back the process, thread, and unraisable hooks held at entry."""
    monkeypatch.setattr(sys, "excepthook", lambda *_: None)
    monkeypatch.setattr(threading, "excepthook", lambda *_: None)
    monkeypatch.setattr(sys, "unraisablehook", lambda *_: None)
    before = (sys.excepthook, threading.excepthook, sys.unraisablehook)
    with unhandled(log):
        assert all(current is not held for current, held in zip((sys.excepthook, threading.excepthook, sys.unraisablehook), before, strict=True))
    assert (sys.excepthook, threading.excepthook, sys.unraisablehook) == before


def test_a_hook_installed_over_the_scope_stays_and_reaches_the_held_hook_unlogged(log: BoundLogger, written: io.StringIO, held: list[type[BaseException]], monkeypatch: pytest.MonkeyPatch) -> None:
    """A hook another owner installs over the scope's stays after exit, and an exception it passes on reaches the held hook without a record."""
    monkeypatch.setattr(sys, "excepthook", lambda kind, _value, _frames: held.append(kind))
    with unhandled(log):
        installed = sys.excepthook
        monkeypatch.setattr(sys, "excepthook", functools.partial(installed))
        over = sys.excepthook
    error = _raised(ValueError("frames"))
    sys.excepthook(type(error), error, error.__traceback__)
    assert sys.excepthook is over
    assert (written.getvalue(), held) == ("", [ValueError])


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture
def held() -> list[type[BaseException]]:
    """Returns the exception types each hook held before the scope received."""
    return []
