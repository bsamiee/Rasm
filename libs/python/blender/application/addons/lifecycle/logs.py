"""The add-on's log over the standard library's logging."""

from collections.abc import Callable, Generator
from contextlib import AbstractContextManager, closing, contextmanager, ExitStack
from functools import wraps
import logging
from pathlib import Path
import subprocess
from threading import Lock
from time import monotonic
from typing import ClassVar, override, Self

import bpy
from concurrent_log_handler import ConcurrentRotatingFileHandler
from expression import Error, Option
from structlog.dev import ConsoleRenderer
from structlog.stdlib import BoundLogger, filter_by_level, LoggerFactory

from rasm.addons.registration.lifetimes import EventListeners
from rasm.datablocks.errors import report
from rasm.records.faults import Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class Log(AbstractContextManager["Log"]):
    """Rotated log file of one enabled add-on, recording each fault once per open file.

    A subclass adds what an add-on needs beyond the file by overriding `acquire`, `handler` and `traced`.
    """

    __slots__ = ("_listeners", "_lock", "_recorded", "_scope", "folder", "logger", "service", "version")

    size: ClassVar[int] = 8 << 20
    files: ClassVar[int] = 7
    preferences: ClassVar[type[bpy.types.PropertyGroup] | None] = None

    def __init__(self, package: str, folder: Path, /, *, service: str, version: str, listeners: EventListeners | None = None) -> None:
        """Name the log of an extension package under its user folder."""
        self.folder, self.service, self.version = folder / "logs", service, version
        self.logger = self.bound_logger(package)
        self._listeners, self._scope, self._lock = listeners or EventListeners(), ExitStack(), Lock()
        self._recorded: set[str] = set()

    @staticmethod
    def bound_logger(package: str, /) -> BoundLogger:
        """Return the structured logger over the standard library's logger of the package."""
        return BoundLogger(LoggerFactory()(package), (filter_by_level, ConsoleRenderer(colors=False, pad_event_to=0)), {})

    @property
    def path(self) -> Path:
        """Log file of the add-on."""
        return self.folder / f"{self.service}.log"

    def handler(self, path: Path, /) -> logging.Handler:
        """Return the handler writing a rotated log file in the add-on's format, for its own log or a program it starts.

        Blender sessions sharing the extension take turns under a lock file beside it.
        """
        path.parent.mkdir(parents=True, exist_ok=True)
        handler = ConcurrentRotatingFileHandler(path, maxBytes=self.size, backupCount=self.files, encoding="utf-8")
        handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(name)s %(message)s"))
        return handler

    # --- [LIFECYCLE]

    @override
    def __enter__(self) -> Self:
        self._opened()
        return self

    @override
    def __exit__(self, *_: object) -> None:
        self._scope.close()

    def _opened(self) -> None:
        with ExitStack() as stack:
            self.acquire(stack)
            self._listeners.attached(stack, self._renewed, bpy.app.handlers.load_post)
            self._scope.push(stack.pop_all())

    def acquire(self, stack: ExitStack, /) -> None:
        """Open the log file until the stack closes."""
        self.write_to(stack, stack.enter_context(closing(self.handler(self.path))), logging.INFO)

    def write_to(self, stack: ExitStack, handler: logging.Handler, level: int, /) -> None:
        """Send entries at or above a level to the handler until the stack closes."""
        stack.callback(self.logger.setLevel, self.logger.level)
        self.logger.setLevel(level)
        self.logger.addHandler(handler)
        stack.callback(self.logger.removeHandler, handler)

    def configure(self, held: bpy.types.PropertyGroup, /) -> Outcome[None]:
        """Apply the settings of the `preferences` form, which a subclass stating one overrides."""
        return Error(Fault.of(Reason.ABSENT, type(self), member=type(held)))

    def _renewed(self, *_: object) -> None:
        with self._lock:
            self._recorded.clear()

    # --- [RECORDING]

    def record(self, faults: tuple[Fault, ...], /, *, level: int = logging.ERROR) -> None:
        """Log one occurrence of each fault per open file, as a warning where a caller or the user hears of it as well."""
        with self._lock:
            fresh = {message: fault for fault in faults if (message := fault.message) not in self._recorded}
            self._recorded.update(fresh)

        for message, fault in fresh.items():
            match fault.cause:
                case subprocess.CalledProcessError() as cause:
                    detail = {"returncode": cause.returncode, "output": cause.output}
                case BaseException() as cause:
                    detail = {"exc_info": cause}
                case _:
                    detail = {}
            self.logger.log(level, "Refused", report=report(fault)[0], message=message, **detail)

    def faults[T](self, result: Outcome[T], /) -> None:
        """Log any faults of a result."""
        self.record(result.swap().default_value(()))

    def to_option[T](self, result: Outcome[T], /) -> Option[T]:
        """Return the value of a result, with any faults logged."""
        self.faults(result)
        return result.to_option()

    def logging_faults[**P, T](self, callback: Callable[P, Outcome[T]], /) -> Callable[P, Option[T]]:
        """Return the callback with its faults logged and its value as an option."""

        @wraps(callback)
        def called(*args: P.args, **kwargs: P.kwargs) -> Option[T]:
            return self.to_option(callback(*args, **kwargs))

        return called

    @contextmanager
    def logging_raises(self) -> Generator[None]:
        """Log an exception leaving the scope with its traceback."""
        try:
            yield
        except Exception as error:
            self.logger.log(logging.ERROR, "Raised", exc_info=error)
            raise

    # --- [OPERATIONS]

    def traced[T](self, name: str, operation: Callable[[], Outcome[T]], /) -> Outcome[T]:
        """Run a named operator or command and log its duration and any exception it raises. A log with tracing records it as a span."""
        started = monotonic()
        with self.logging_raises():
            result = operation()
        self.logger.debug("Operation ended", operation=name, seconds=round(monotonic() - started, 3), succeeded=result.is_ok())
        return result

    @contextmanager
    def commanded(self, command: str, /) -> Generator[None]:
        """Write to the log file of a command-line command while it runs."""
        service = self.service
        self._scope.close()
        try:
            self.service = command
            self._opened()
            yield
        finally:
            self._scope.close()
            self.service = service
            self._opened()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Log"]
