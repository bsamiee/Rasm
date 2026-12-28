"""Exceptions nobody caught inside `instrument_package`: their entries, the package they belong to, and the hooks held before and after."""

from collections.abc import Callable, Iterator
from contextlib import AbstractContextManager
import functools
import gc
import io
import sys
import threading

import msgspec
from opentelemetry.sdk.trace import TracerProvider
import pytest

from rasm.telemetry.package import instrument_package

# --- [VALUES] ---------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("log_settings")

# --- [OPERATIONS] -----------------------------------------------------------------------


def _raised(error: BaseException, /) -> BaseException:
    with pytest.raises(type(error)) as caught:
        raise error
    return caught.value


def _fail() -> None:
    raise LookupError("no frame")


# --- [FIXTURES] -------------------------------------------------------------------------


class _Collected:
    """Object whose finalizer raises, so the interpreter hands its exception to `sys.unraisablehook`."""

    def __del__(self) -> None:
        raise ValueError("finalizer failed")


@pytest.fixture
def held() -> list[type[BaseException]]:
    """Returns the exception types each hook held before the scope received."""
    return []


@pytest.fixture
def recorded(written: io.StringIO) -> Callable[[str], AbstractContextManager[TracerProvider]]:
    """Records a package's log in the stream the case reads."""
    return lambda package: instrument_package(package, written, service="suite")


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
    recorded: Callable[[str], AbstractContextManager[TracerProvider]],
    entries: Callable[[], Iterator[dict[str, object]]],
    held: list[type[BaseException]],
    monkeypatch: pytest.MonkeyPatch,
    error: BaseException,
    package: str,
    expected: list[tuple[str, str, str, str]],
) -> None:
    """An exception with a frame in the package is one `FATAL` entry, one of another package or an interrupt is none, and the hook held before receives each."""
    monkeypatch.setattr(sys, "excepthook", lambda kind, _value, _frames: held.append(kind))
    with recorded(package):
        caught = _raised(error)
        sys.excepthook(type(caught), caught, caught.__traceback__)
    assert [(line["severity_text"], line["body"], line["event_name"], msgspec.convert(line["attributes"], dict[str, object])["exception.type"]) for line in entries()] == expected
    assert held == [type(error)]


def test_an_exception_ending_a_thread_is_one_error_entry(
    recorded: Callable[[str], AbstractContextManager[TracerProvider]], entries: Callable[[], Iterator[dict[str, object]]], held: list[type[BaseException]], monkeypatch: pytest.MonkeyPatch
) -> None:
    """An exception ending a thread writes an `ERROR` entry and reaches the thread hook held before."""
    monkeypatch.setattr(threading, "excepthook", lambda arguments: held.append(arguments.exc_type))
    with recorded(__name__):
        thread = threading.Thread(target=_fail)
        thread.start()
        thread.join()
    assert [(line["severity_text"], line["event_name"]) for line in entries()] == [("ERROR", "LookupError")]
    assert held == [LookupError]


def test_an_unraisable_exception_is_one_error_entry(
    recorded: Callable[[str], AbstractContextManager[TracerProvider]], entries: Callable[[], Iterator[dict[str, object]]], held: list[type[BaseException]], monkeypatch: pytest.MonkeyPatch
) -> None:
    """An exception a finalizer raises writes an `ERROR` entry and reaches the unraisable hook held before."""
    monkeypatch.setattr(sys, "unraisablehook", lambda arguments: held.append(arguments.exc_type))
    with recorded(__name__):
        _Collected()
        gc.collect()
    assert [(line["severity_text"], line["body"]) for line in entries()] == [("ERROR", "finalizer failed")]
    assert held == [ValueError]


def test_an_exception_leaving_the_scope_is_recorded_and_raised(recorded: Callable[[str], AbstractContextManager[TracerProvider]], entries: Callable[[], Iterator[dict[str, object]]]) -> None:
    """An exception leaving the scope writes a `FATAL` entry and propagates unchanged."""
    with pytest.raises(LookupError, match="no frame"), recorded(__name__):
        _fail()
    assert [(line["severity_text"], line["event_name"]) for line in entries()] == [("FATAL", "LookupError")]


def test_leaving_restores_the_held_hooks(recorded: Callable[[str], AbstractContextManager[TracerProvider]], monkeypatch: pytest.MonkeyPatch) -> None:
    """Leaving puts back the process, thread, and unraisable hooks held at entry."""
    monkeypatch.setattr(sys, "excepthook", lambda *_: None)
    monkeypatch.setattr(threading, "excepthook", lambda *_: None)
    monkeypatch.setattr(sys, "unraisablehook", lambda *_: None)
    before = (sys.excepthook, threading.excepthook, sys.unraisablehook)
    with recorded(__name__):
        assert all(current is not found for current, found in zip((sys.excepthook, threading.excepthook, sys.unraisablehook), before, strict=True))
    assert (sys.excepthook, threading.excepthook, sys.unraisablehook) == before


def test_a_hook_installed_over_the_scope_stays_and_reaches_the_held_hook_unrecorded(
    recorded: Callable[[str], AbstractContextManager[TracerProvider]], written: io.StringIO, held: list[type[BaseException]], monkeypatch: pytest.MonkeyPatch
) -> None:
    """A hook another owner installs over the scope's stays after leaving, and an exception it passes on reaches the held hook without an entry."""
    monkeypatch.setattr(sys, "excepthook", lambda kind, _value, _frames: held.append(kind))
    with recorded(__name__):
        monkeypatch.setattr(sys, "excepthook", functools.partial(sys.excepthook))
        over = sys.excepthook
    error = _raised(ValueError("frames"))
    sys.excepthook(type(error), error, error.__traceback__)
    assert sys.excepthook is over
    assert (written.getvalue(), held) == ("", [ValueError])
