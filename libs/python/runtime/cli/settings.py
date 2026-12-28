"""Options every command of a program shares."""

from dataclasses import dataclass, field
from enum import auto, StrEnum
from pathlib import Path
from typing import Annotated

from cyclopts import Group, Parameter

from rasm.telemetry.settings import LogSettings

# --- [TYPES] ----------------------------------------------------------------------------


class Format(StrEnum):
    """Forms a result takes on standard output."""

    TEXT = auto()
    JSONL = auto()


class LogTarget(StrEnum):
    """Destinations of the log."""

    FILE = auto()
    STDERR = auto()


@Parameter(name="*", group=Group.create_ordered("Process"), negative=())
@dataclass(frozen=True, slots=True, kw_only=True)
class Settings:
    """Output, log, and folders of one command line. `--log-<field>` sets each field of `LogSettings`."""

    format: Format | None = field(default=None, metadata={"doc": "Results as readable text or as one JSON value per line. Text on a terminal and JSON lines elsewhere when omitted."})
    log: Annotated[LogSettings, Parameter(name="*", name_transform="log-{}".format)] = field(default_factory=LogSettings)
    log_target: LogTarget = field(default=LogTarget.FILE, metadata={"doc": "Log to the rotated file every process of the program appends to, or to standard error, which a container collects."})
    output_dir: Path | None = field(
        default=None, metadata={"doc": "Folder of logs, images, video, and audio, each in its own subfolder. The per-user log folder, and the cache folder for the others, when omitted."}
    )
    config_dir: Path | None = field(default=None, metadata={"doc": "Folder of settings, the per-user configuration folder when omitted."})
    data_dir: Path | None = field(default=None, metadata={"doc": "Folder of files the program cannot make again, the per-user data folder when omitted."})
    cache_dir: Path | None = field(default=None, metadata={"doc": "Folder of files the program can make again, the per-user cache folder when omitted."})
    state_dir: Path | None = field(default=None, metadata={"doc": "Folder of files kept between runs, the per-user state folder when omitted."})
    runtime_dir: Path | None = field(default=None, metadata={"doc": "Folder of sockets and locks of running processes, the per-user runtime folder when omitted."})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
