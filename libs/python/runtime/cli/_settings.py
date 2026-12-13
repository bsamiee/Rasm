"""Settings every command-line tool reads before its command, from flags and the tool's own variables, and the kinds of folder an invocation supplies its command."""

from dataclasses import dataclass, field
from enum import auto, StrEnum
from pathlib import Path
from typing import Annotated, Final

from cyclopts import Group, Parameter
lazy from platformdirs import PlatformDirs

from rasm.telemetry import LogSettings

# --- [TYPES] ----------------------------------------------------------------------------


class Folder(StrEnum):
    """Kinds of folder a tool writes, each the name of the command parameter an invocation supplies it to and of its subfolder under the output folder."""

    LOG = auto()
    IMAGE = auto()
    VIDEO = auto()
    AUDIO = auto()
    CACHE = auto()
    STATE = auto()
    RUNTIME = auto()


# --- [MODELS] ---------------------------------------------------------------------------


@Parameter(name="*", group=Group.create_ordered("Process"))
@dataclass(frozen=True, slots=True, kw_only=True)
class Settings:
    """Settings every tool reads before its command, each a flag and the variable `<TOOL>_<FLAG>` a `cyclopts.config.Env` source of the tool's meta app names, a log field left unset by both reading `LOG_<FIELD>`.

    Attributes:
        log: Levels and rotation of the log, each field the flag `--log-<field>`, one logger's level `--log-filter.<logger>`, a size, age, or count outside its bounds refused as a usage error.
        log_target: Destination of the log: `file` for the rotated file `<log folder>/<tool>.log` every process of the tool appends to, `stderr` for the standard error a container collects.
        output_dir: Folder of logs, images, video, and audio, each kind in its own subfolder, the tool's per-user log folder and its cache folder by kind when omitted.
        cache_dir: Folder of files the tool can make again, the per-user cache folder when omitted.
        state_dir: Folder of files kept between runs, the per-user state folder when omitted.
        runtime_dir: Folder of sockets and locks of running processes, the per-user runtime folder when omitted.
    """

    log: Annotated[LogSettings, Parameter(name="*", name_transform="log-{}".format)] = field(default_factory=LogSettings)
    log_target: str = "file"
    output_dir: Path | None = None
    cache_dir: Path | None = None
    state_dir: Path | None = None
    runtime_dir: Path | None = None

    def folder(self, kind: Folder, tool: str, /) -> Path:
        """Returns the folder of a kind, not created: its flag or variable, the output kinds a subfolder of the output folder, else the tool's own per-user folder of the kind, logs in `~/Library/Logs/<tool>` on macOS."""
        platform = PlatformDirs(tool, appauthor=False)
        match kind, self.output_dir:
            case Folder.CACHE, _:
                return (self.cache_dir or platform.user_cache_path).expanduser()
            case Folder.STATE, _:
                return (self.state_dir or platform.user_state_path).expanduser()
            case Folder.RUNTIME, _:
                return (self.runtime_dir or platform.user_runtime_path).expanduser()
            case _, Path() as output:
                return output.expanduser() / kind
            case Folder.LOG, None:
                return platform.user_log_path
            case _:
                return platform.user_cache_path / kind


DEFAULTS: Final = Settings()

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DEFAULTS", "Folder", "Settings"]
