"""Exceptions nobody caught inside `instrument_package`: their entries, the package they belong to, and the hooks held before and after."""

from collections.abc import Callable
import functools
import gc
import io
import sys
import threading
from types import ModuleType

import msgspec
import pytest

from rasm.telemetry.package import instrument_package

# --- [VALUES] ---------------------------------------------------------------------------

_LOG = msgspec.json.Decoder(dict[str, object])

# --- [OPERATIONS] -----------------------------------------------------------------------


def _raised(error: BaseException, /) -> BaseException:
    with pytest.raises(type(error)) as caught:
        raise error
    return caught.value


def _fail() -> None:
    raise LookupError("no frame")


def _end_a_thread() -> None:
    thread = threading.Thread(target=_fail)
    thread.start()
    thread.join()


# --- [FIXTURES] -------------------------------------------------------------------------


class _Collected:
    """Object whose finalizer raises, so the interpreter hands its exception to `sys.unraisablehook`."""

    def __del__(self) -> None:
        raise ValueError("finalizer failed")


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize(
    "error,package,expected",
    [
        (KeyError("frames"), __name__, [("FATAL", "'frames'", "KeyError", "KeyError")]),
        (ValueError("frames"), __name__.partition(".")[0], [("FATAL", "frames", "ValueError", "ValueError")]),
        (ValueError("frames"), "elsewhere", []),
        (KeyboardInterrupt(), __name__, []),
    ],
)
def test_process_hook_records_the_package_and_passes_everything_on(
    written: io.StringIO, monkeypatch: pytest.MonkeyPatch, error: BaseException, package: str, expected: list[tuple[str, str, str, str]]
) -> None:
    """An exception with a frame in the package is one `FATAL` entry, one of another package or an interrupt is none, and the hook held before receives each."""
    held = list[type[BaseException]]()
    monkeypatch.setattr(sys, "excepthook", lambda kind, _value, _frames: held.append(kind))
    with instrument_package(package, written, service="suite"):
        caught = _raised(error)
        sys.excepthook(type(caught), caught, caught.__traceback__)
    assert [
        (line["severity_text"], line["body"], line["event_name"], msgspec.convert(line["attributes"], dict[str, object])["exception.type"]) for line in _LOG.decode_lines(written.getvalue())
    ] == expected
    assert held == [type(error)]


@pytest.mark.parametrize(
    "owner,hook,work,expected", [(threading, "excepthook", _end_a_thread, ("ERROR", "no frame", "LookupError")), (sys, "unraisablehook", _Collected, ("ERROR", "finalizer failed", "ValueError"))]
)
def test_an_exception_no_caller_can_catch_is_one_error_entry(
    written: io.StringIO, monkeypatch: pytest.MonkeyPatch, owner: ModuleType, hook: str, work: Callable[[], object], expected: tuple[str, str, str]
) -> None:
    """An exception that ends a thread or that a finalizer raises writes an `ERROR` entry and reaches the hook held before."""
    held = list[type[BaseException]]()
    monkeypatch.setattr(owner, hook, lambda arguments: held.append(arguments.exc_type))
    with instrument_package(__name__, written, service="suite"):
        work()
        gc.collect()
    line = _LOG.decode(written.getvalue())
    assert (line["severity_text"], line["body"], line["event_name"]) == expected
    assert [kind.__name__ for kind in held] == [expected[-1]]


def test_an_exception_leaving_the_scope_is_recorded_and_raised(written: io.StringIO) -> None:
    """An exception leaving the scope writes a `FATAL` entry and propagates unchanged."""
    with pytest.raises(LookupError, match="no frame"), instrument_package(__name__, written, service="suite"):
        _fail()
    line = _LOG.decode(written.getvalue())
    assert (line["severity_text"], line["event_name"]) == ("FATAL", "LookupError")


def test_leaving_restores_the_held_hooks(written: io.StringIO, monkeypatch: pytest.MonkeyPatch) -> None:
    """Leaving puts back the process, thread, and unraisable hooks held at entry."""
    monkeypatch.setattr(sys, "excepthook", lambda *_: None)
    monkeypatch.setattr(threading, "excepthook", lambda *_: None)
    monkeypatch.setattr(sys, "unraisablehook", lambda *_: None)
    before = (sys.excepthook, threading.excepthook, sys.unraisablehook)
    with instrument_package(__name__, written, service="suite"):
        assert all(current is not found for current, found in zip((sys.excepthook, threading.excepthook, sys.unraisablehook), before, strict=True))
    assert (sys.excepthook, threading.excepthook, sys.unraisablehook) == before


def test_a_hook_installed_over_the_scope_stays_and_reaches_the_held_hook_unrecorded(written: io.StringIO, monkeypatch: pytest.MonkeyPatch) -> None:
    """A hook another owner installs over the scope's stays after leaving, and an exception it passes on reaches the held hook without an entry."""
    held = list[type[BaseException]]()
    monkeypatch.setattr(sys, "excepthook", lambda kind, _value, _frames: held.append(kind))
    with instrument_package(__name__, written, service="suite"):
        monkeypatch.setattr(sys, "excepthook", functools.partial(sys.excepthook))
        over = sys.excepthook
    error = _raised(ValueError("frames"))
    sys.excepthook(type(error), error, error.__traceback__)
    assert sys.excepthook is over
    assert (written.getvalue(), held) == ("", [ValueError])
