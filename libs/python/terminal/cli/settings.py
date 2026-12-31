"""Options every command of a program shares, and the file they and a command's own are read from."""

from dataclasses import dataclass, field
from enum import auto, StrEnum
from pathlib import Path
from typing import Annotated

from cyclopts import App, ArgumentCollection, config, Group, Parameter

from rasm.cli.folders import Folders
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
    config_dir: Path | None = field(
        default=None, metadata={"doc": "Folder of `config.toml`, which holds options by name, those of a subcommand in a table named for it. The per-user configuration folder when omitted."}
    )
    data_dir: Path | None = field(default=None, metadata={"doc": "Folder of files the program cannot make again, the per-user data folder when omitted."})
    cache_dir: Path | None = field(default=None, metadata={"doc": "Folder of files the program can make again, the per-user cache folder when omitted."})
    state_dir: Path | None = field(default=None, metadata={"doc": "Folder of files kept between runs, the per-user state folder when omitted."})
    runtime_dir: Path | None = field(default=None, metadata={"doc": "Folder of sockets and locks of running processes, the per-user runtime folder when omitted."})

    def folders(self, program: str, /) -> Folders:
        """Returns the program's folders with the ones chosen in place."""
        return Folders.of(program, output=self.output_dir, config=self.config_dir, data=self.data_dir, cache=self.cache_dir, state=self.state_dir, runtime=self.runtime_dir)


class SettingsFile:
    """`config.toml` in the folder of settings, as a source of options: those of a subcommand in a table named for it, every other one at the top."""

    def __init__(self, program: str, shared: App, /) -> None:
        """Reads the folder from the options every command shares, which `shared` parses first."""
        self._program, self._shared = program, shared
        self._file: config.Toml | None = None

    def __call__(self, app: App, commands: tuple[str, ...], arguments: ArgumentCollection, /) -> None:
        """Fills the arguments neither the command line nor a variable states. A process with no home folder and no `--config-dir` has no file."""
        if app is self._shared or self._file is None:
            stated = arguments["--config-dir"].tokens if app is self._shared else ()
            try:
                folder = Folders.of(self._program, config=next((Path(token.value) for token in stated), None)).config
            except RuntimeError:
                self._file = None
                return
            self._file = config.Toml(folder / "config.toml")
        self._file(app, commands, arguments)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
