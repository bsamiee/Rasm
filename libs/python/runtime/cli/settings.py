"""Settings every command-line tool reads before its command, from flags and the tool's own variables, and the kinds of folder an invocation supplies its command."""

from dataclasses import dataclass, field
from enum import auto, StrEnum
from pathlib import Path
from typing import Annotated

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


class LogTarget(StrEnum):
    """Destinations supported by the invocation's structured log."""

    FILE = auto()
    STDERR = auto()


@Parameter(name="*", group=Group.create_ordered("Process"))
@dataclass(frozen=True, slots=True, kw_only=True)
class Settings:
    """Process options for a Cyclopts meta command.

    Log options use `--log-<field>`. A meta app's `cyclopts.config.Env` source can also supply them. Log fields omitted by both use `LogSettings` defaults.
    """

    log: Annotated[LogSettings, Parameter(name="*", name_transform="log-{}".format)] = field(default_factory=LogSettings, doc="Levels and rotation of the log.")
    log_target: str = field(
        default=LogTarget.FILE.value,
        doc="Destination of the log: `file` for the rotated file `<log folder>/<tool>.log` every process of the tool appends to, `stderr` for the standard error a container collects.",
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Folder", "LogTarget", "Settings"]
