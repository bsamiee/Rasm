"""Settings of a log: the levels its loggers pass, and the rotation and retention of its file."""

__lazy_modules__ = ("concurrent_log_handler", "logging", "msgspec", "structlog.stdlib", "structlog.typing", f"{__package__}.logs")

from collections.abc import Callable, Iterator
from dataclasses import dataclass, field
from datetime import timedelta
import logging
import os
from pathlib import Path
from typing import TextIO

from concurrent_log_handler import ConcurrentTimedRotatingFileHandler
import msgspec
from structlog.stdlib import BoundLogger, NAME_TO_LEVEL
from structlog.typing import Processor

from rasm.telemetry.logs import formatter

# --- [TYPES] ----------------------------------------------------------------------------


def _variable[T](name: str, /, *, default: T) -> Callable[[], T]:
    key = f"LOG_{name.upper()}"

    def read() -> T:
        text = os.environ.get(key, "")
        try:
            return msgspec.convert(text, type(default), strict=False) if text else default
        except msgspec.ValidationError as error:
            raise ValueError(f"{key} holds {text!r}. {error}") from error

    return read


@dataclass(frozen=True, slots=True, kw_only=True)
class LogSettings:
    """Settings of a log, each field read from its argument, else from the variable `LOG_<FIELD>`, else its default.

    Level names are structlog's, in any case and with space around them. A name it does not know leaves the default level in place, or a named logger as it is.
    `filter` holds comma-separated `<logger>=<level>` pairs, the grammar every runtime's `LOG_FILTER` reads, so one value serves a process tree.
    Files rotate by a positive size and count and an age of at least one second.
    """

    level: str = field(default_factory=_variable("level", default="info"), metadata={"doc": "Least severe entry the program's own loggers pass."})
    filter: str = field(
        default_factory=_variable("filter", default=""),
        metadata={"doc": "Level of each named logger as comma-separated `<logger>=<level>` pairs, over the program's level and the `warning` every other logger passes."},
    )
    size: int = field(default_factory=_variable("size", default=8 << 20), metadata={"doc": "Bytes the log file reaches before it rotates, one or more."})
    age: timedelta = field(default_factory=_variable("age", default=timedelta(days=1)), metadata={"doc": "Age the log file reaches before it rotates, in whole seconds, one or more."})
    files: int = field(default_factory=_variable("files", default=7), metadata={"doc": "Rotated files kept of the log file, and crash logs of exited processes holding a dump, one or more."})
    gzip: bool = field(default_factory=_variable("gzip", default=False), metadata={"doc": "Whether each rotated log file is compressed."})

    def levels(self, *names: str) -> dict[str, int]:
        """Level of each logger: `level` for the names given, and over it what `filter` states for any logger."""
        level = _level(self.level)
        return dict.fromkeys(names, logging.INFO if level is None else level) | {name: chosen for name, _, chosen in _filtered(self.filter) if chosen is not None}

    def warn_unknown(self, log: BoundLogger, /) -> None:
        """Logs one warning for each level name nobody knows, with the names accepted."""
        named = (("level", self.level, _level(self.level)), *(("filter", f"{name}={text}", level) for name, text, level in _filtered(self.filter)))
        for setting, value, level in named:
            if level is None:
                log.warning("Log level unknown", setting=setting, value=value, accepted=" ".join(NAME_TO_LEVEL))

    def handler(self, sink: Path | TextIO, /, *added: Processor, service: str, version: str = "") -> logging.Handler:
        """Returns the handler writing each entry and each standard library record as one JSON line.

        Processes appending to one path rotate it under a lock file beside it, name each rotated file by its UTC time, and keep the newest `files`.
        The path's folder is created, a refusal raising `OSError`.

        Args:
            sink: Log file, or the stream of a process whose standard error is its log.
            added: Processors reading each entry after its timestamp, code location, and redaction, before its fields nest under `attributes`.
            service: Service name of every line, the program or plug-in.
            version: Service version of every line.

        Raises:
            ValueError: A file rotation setting below its bound.
        """
        match sink:
            case Path():
                seconds = self.age // timedelta(seconds=1)
                if refused := tuple(name for name, count in (("size", self.size), ("files", self.files), ("age", seconds)) if count < 1):
                    raise ValueError(f"LogSettings refuses {', '.join(refused)} below its bound")
                sink.parent.mkdir(parents=True, exist_ok=True)
                handler: logging.Handler = ConcurrentTimedRotatingFileHandler(
                    sink, when="S", interval=seconds, backupCount=self.files, encoding="utf-8", utc=True, maxBytes=self.size, use_gzip=self.gzip
                )
            case _:
                handler = logging.StreamHandler(sink)
        handler.setFormatter(formatter(*added, service=service, version=version))
        return handler


# --- [OPERATIONS] -----------------------------------------------------------------------


def _level(name: str, /) -> int | None:
    return NAME_TO_LEVEL.get(name.strip().lower())


def _filtered(text: str, /) -> Iterator[tuple[str, str, int | None]]:
    return ((name.strip(), level, _level(level)) for name, _, level in (pair.partition("=") for pair in text.split(",") if pair.strip()))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LogSettings"]
