"""Settings of one program's log: the levels its loggers pass, and the rotation and retention of its file, each field read from its argument, else from the variable `LOG_<FIELD>`, else its default."""

__lazy_modules__ = ("concurrent_log_handler", "logging", "msgspec", "structlog.stdlib", "structlog.typing", f"{__package__}._entries")

from collections.abc import Callable
import copy
from dataclasses import dataclass, field
from datetime import timedelta
import logging
import os
from pathlib import Path
from typing import TextIO

from concurrent_log_handler import ConcurrentTimedRotatingFileHandler
import msgspec
from structlog.stdlib import NAME_TO_LEVEL
from structlog.typing import Processor

from ._entries import formatter

# --- [OPERATIONS] -----------------------------------------------------------------------


def _variable[T](name: str, form: type[T], default: T, /) -> Callable[[], T]:
    """Returns the default factory of a field: the variable `LOG_<NAME>` converted to its form, an object or array read as JSON and any other value as its text, else a copy of the default."""

    def read() -> T:
        match os.environ.get(f"LOG_{name.upper()}"):
            case None:
                return copy.copy(default)
            case text:
                return msgspec.convert(msgspec.json.decode(text) if text.lstrip().startswith(("{", "[")) else text, form, strict=False)

    return read


def _named(name: str, /) -> str:
    """Returns a level name as structlog spells it, in lower case with surrounding space removed."""
    return name.strip().lower()


# --- [MODELS] ---------------------------------------------------------------------------


@dataclass(frozen=True, slots=True, kw_only=True)
class LogSettings:
    """Settings of one program's log, each field read from its argument, else from the variable `LOG_<FIELD>`, else its default.

    Level names are structlog's, read in any case with surrounding space ignored, and a name no stdlib level holds reads as `NOTSET`.
    A size, age, or count outside its bounds raises `ValueError` and an unknown field `TypeError` at construction.

    Attributes:
        level: Least severe entry the program's own loggers pass.
        filter: Level of each named logger, over the program's level and the `warning` every other logger passes.
        size: Bytes the log file reaches before it rotates.
        age: Age the log file reaches before it rotates, in whole seconds.
        files: Rotated files kept of the log file, and crash logs of exited processes holding a dump.
        gzip: Whether each rotated log file is compressed.
    """

    level: str = field(default_factory=_variable("level", str, "info"))
    filter: dict[str, str] = field(default_factory=_variable("filter", dict[str, str], {}))
    size: int = field(default_factory=_variable("size", int, 8 << 20))
    age: timedelta = field(default_factory=_variable("age", timedelta, timedelta(days=1)))
    files: int = field(default_factory=_variable("files", int, 7))
    gzip: bool = field(default_factory=_variable("gzip", bool, False))

    def __post_init__(self) -> None:
        """Refuses a size or count below one and an age below one second, naming each refused field."""
        match tuple(name for name, refused in (("size", self.size < 1), ("files", self.files < 1), ("age", self.age < timedelta(seconds=1))) if refused):
            case ():
                return
            case refused:
                raise ValueError(f"LogSettings refuses {', '.join(refused)} below its bound")

    @property
    def severity(self) -> int:
        """Stdlib level of `level`."""
        return NAME_TO_LEVEL.get(_named(self.level), logging.NOTSET)

    @property
    def overrides(self) -> dict[str, int]:
        """Stdlib level of each logger `filter` names."""
        return {scope: NAME_TO_LEVEL.get(_named(name), logging.NOTSET) for scope, name in self.filter.items()}

    @property
    def unrecognized(self) -> tuple[tuple[str, str, str], ...]:
        """Setting, value, and accepted values of each level name no stdlib level holds."""
        named = (("level", self.level, self.level), *(("filter", f"{scope}={name}", name) for scope, name in self.filter.items()))
        return tuple((setting, value, " ".join(NAME_TO_LEVEL)) for setting, value, name in named if _named(name) not in NAME_TO_LEVEL)

    def handler(self, sink: Path | TextIO, /, *added: Processor, service: str, version: str) -> logging.Handler:
        """Returns the stdlib handler writing each record it receives as one JSON line, a structlog entry and a `logging` record alike, appended to a path it rotates under the settings or written to a stream.

        Lines hold what `formatter` renders, and every process appending to a path rotates it under the lock file `.__<name>.lock` beside it, `<name>` the path's name without a `.log` suffix, each rotated file named by its UTC time and the newest `files` kept.
        The path's folder is created, a refusal raising `OSError`.

        Args:
            sink: Log file, or the stream of a process whose standard error is its log.
            added: Processors reading each entry after its timestamp, code location, and redaction, before its fields nest under `attributes`.
            service: Service name of every line, the program or plug-in.
            version: Service version of every line.
        """
        match sink:
            case Path():
                sink.parent.mkdir(parents=True, exist_ok=True)
                handler: logging.Handler = ConcurrentTimedRotatingFileHandler(
                    sink, when="S", interval=self.age // timedelta(seconds=1), backupCount=self.files, encoding="utf-8", utc=True, maxBytes=self.size, use_gzip=self.gzip
                )
            case _:
                handler = logging.StreamHandler(sink)
        handler.setFormatter(formatter(*added, service=service, version=version))
        return handler


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LogSettings"]
