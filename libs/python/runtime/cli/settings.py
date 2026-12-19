"""Settings every command-line tool reads before its command, from flags and the tool's own variables, and the kinds of folder an invocation supplies its command."""

from dataclasses import dataclass, field
from enum import auto, StrEnum
from pathlib import Path
from typing import Annotated, Final

from cyclopts import Group, Parameter
lazy from platformdirs import PlatformDirs

from rasm.telemetry.settings import LogSettings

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


# --- [CONSTANTS] ------------------------------------------------------------------------

_FLAG: Final = "log-{}".format

# --- [OPERATIONS] -----------------------------------------------------------------------


def _bounded(_: type, settings: Settings, /) -> None:
    """Refuses log settings outside their bounds, from a flag, a variable, or the defaults alike, as a usage error naming each flag."""
    match settings.log.refused:
        case (_, *_) as refused:
            raise ValueError(f"{', '.join(f'--{_FLAG(name)}' for name in refused)} below its bound")
        case _:
            pass


# --- [MODELS] ---------------------------------------------------------------------------


@Parameter(name="*", group=Group.create_ordered("Process"), validator=_bounded)
@dataclass(frozen=True, slots=True, kw_only=True)
class Settings:
    """Settings every tool reads before its command, each a flag and the variable `<TOOL>_<FLAG>` a `cyclopts.config.Env` source of the tool's meta app names, a log field left unset by both reading `LOG_<FIELD>`.

    Log fields are the flags `--log-<field>`, `--log-filter` taking comma-separated `<logger>=<level>` pairs, and a size, age, or count outside its bounds is refused as a usage error.
    Each field's description is its `doc`.
    """

    log: Annotated[LogSettings, Parameter(name="*", name_transform=_FLAG)] = field(default_factory=LogSettings, doc="Levels and rotation of the log.")
    log_target: str = field(
        default="file", doc="Destination of the log: `file` for the rotated file `<log folder>/<tool>.log` every process of the tool appends to, `stderr` for the standard error a container collects."
    )
    output_dir: Path | None = field(
        default=None, doc="Folder of logs, images, video, and audio, each kind in its own subfolder, the tool's per-user log folder and its cache folder by kind when omitted."
    )
    cache_dir: Path | None = field(default=None, doc="Folder of files the tool can make again, the per-user cache folder when omitted.")
    state_dir: Path | None = field(default=None, doc="Folder of files kept between runs, the per-user state folder when omitted.")
    runtime_dir: Path | None = field(default=None, doc="Folder of sockets and locks of running processes, the per-user runtime folder when omitted.")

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
