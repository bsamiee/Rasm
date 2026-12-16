"""Settings of one program's log: the levels its loggers pass, and the rotation and retention of its file, each field read from its argument, else from the variable `LOG_<FIELD>`, else its default."""

__lazy_modules__ = ("concurrent_log_handler", "logging", "msgspec", "opentelemetry.logs", "structlog.stdlib", "structlog.typing", f"{__package__}._entries")

from collections.abc import Callable
from dataclasses import dataclass, field
from datetime import timedelta
import logging
import os
from pathlib import Path
from typing import TextIO

from concurrent_log_handler import ConcurrentTimedRotatingFileHandler
import msgspec
from opentelemetry.logs import Logger
from structlog.stdlib import NAME_TO_LEVEL
from structlog.typing import Processor

from ._entries import formatter

# --- [OPERATIONS] -----------------------------------------------------------------------


def _variable[T](name: str, form: type[T], /, *, default: T) -> Callable[[], T]:
    """Returns the default factory of a field: the variable `LOG_<NAME>` converted from its text to its form, else the default."""

    def read() -> T:
        match os.environ.get(f"LOG_{name.upper()}"):
            case None:
                return default
            case text:
                return msgspec.convert(text, form, strict=False)

    return read


def _named(name: str, /) -> str:
    """Returns a level name as structlog spells it, in lower case with surrounding space removed."""
    return name.strip().lower()


def _pairs(text: str, /) -> tuple[tuple[str, str], ...]:
    """Returns the logger and level name of each comma-separated `<logger>=<level>` pair, the logger's surrounding space removed, a pair holding no `=` naming the empty level."""
    return tuple((scope.strip(), name) for scope, _, name in (pair.partition("=") for pair in text.split(",") if pair.strip()))


# --- [MODELS] ---------------------------------------------------------------------------


@dataclass(frozen=True, slots=True, kw_only=True)
class LogSettings:
    """Settings of one program's log, each field read from its argument, else from the variable `LOG_<FIELD>`, else its default.

    Level names are structlog's, read in any case with surrounding space ignored, and a name no stdlib level holds reads as `NOTSET`.
    `filter` holds comma-separated `<logger>=<level>` pairs, the grammar every runtime's `LOG_FILTER` reads, so one value serves a process tree.
    Construction holds any size, age, and count, `refused` names each outside its bound, and an unknown field raises `TypeError`.
    Each field's description is its metadata `doc`.
    """

    level: str = field(default_factory=_variable("level", str, default="info"), metadata={"doc": "Least severe entry the program's own loggers pass."})
    filter: str = field(
        default_factory=_variable("filter", str, default=""),
        metadata={"doc": "Level of each named logger as comma-separated `<logger>=<level>` pairs, over the program's level and the `warning` every other logger passes."},
    )
    size: int = field(default_factory=_variable("size", int, default=8 << 20), metadata={"doc": "Bytes the log file reaches before it rotates, one or more."})
    age: timedelta = field(default_factory=_variable("age", timedelta, default=timedelta(days=1)), metadata={"doc": "Age the log file reaches before it rotates, in whole seconds, one or more."})
    files: int = field(default_factory=_variable("files", int, default=7), metadata={"doc": "Rotated files kept of the log file, and crash logs of exited processes holding a dump, one or more."})
    gzip: bool = field(default_factory=_variable("gzip", bool, default=False), metadata={"doc": "Whether each rotated log file is compressed."})

    @property
    def refused(self) -> tuple[str, ...]:
        """Name of each field outside its bound: a size or count below one, an age below one second."""
        return tuple(name for name, outside in (("size", self.size < 1), ("files", self.files < 1), ("age", self.age < timedelta(seconds=1))) if outside)

    @property
    def severity(self) -> int:
        """Stdlib level of `level`."""
        return NAME_TO_LEVEL.get(_named(self.level), logging.NOTSET)

    @property
    def overrides(self) -> dict[str, int]:
        """Stdlib level of each logger `filter` names."""
        return {scope: NAME_TO_LEVEL.get(_named(name), logging.NOTSET) for scope, name in _pairs(self.filter)}

    @property
    def unrecognized(self) -> tuple[tuple[str, str, str], ...]:
        """Setting, value, and accepted values of each level name no stdlib level holds."""
        named = (("level", self.level, self.level), *(("filter", f"{scope}={name}", name) for scope, name in _pairs(self.filter)))
        return tuple((setting, value, " ".join(NAME_TO_LEVEL)) for setting, value, name in named if _named(name) not in NAME_TO_LEVEL)

    def handler(self, sink: Path | TextIO, /, *added: Processor, service: str, version: str, export: Callable[[logging.LogRecord], Logger | None] | None = None) -> logging.Handler:
        """Returns the stdlib handler writing each record it receives as one JSON line, a structlog entry and a `logging` record alike, appended to a path it rotates under the settings or written to a stream.

        Lines hold what `formatter` renders, and every process appending to a path rotates it under the lock file `.__<name>.lock` beside it, `<name>` the path's name without a `.log` suffix, each rotated file named by its UTC time and the newest `files` kept.
        The path's folder is created, a refusal raising `OSError`.

        Args:
            sink: Log file, or the stream of a process whose standard error is its log.
            added: Processors reading each entry after its timestamp, code location, and redaction, before its fields nest under `attributes`.
            service: Service name of every line, the program or plug-in.
            version: Service version of every line.
            export: Logger receiving the normalized entry when the record is exported.

        Raises:
            ValueError: A path sink under settings holding a field `refused` names.
        """
        match sink:
            case Path() if refused := self.refused:
                raise ValueError(f"LogSettings refuses {', '.join(refused)} below its bound")
            case Path():
                sink.parent.mkdir(parents=True, exist_ok=True)
                handler: logging.Handler = ConcurrentTimedRotatingFileHandler(
                    sink, when="S", interval=self.age // timedelta(seconds=1), backupCount=self.files, encoding="utf-8", utc=True, maxBytes=self.size, use_gzip=self.gzip
                )
            case _:
                handler = logging.StreamHandler(sink)
        handler.setFormatter(formatter(*added, service=service, version=version, export=export))
        return handler


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LogSettings"]
