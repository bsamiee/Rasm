"""Folders a program reads and writes."""

__lazy_modules__ = ("platformdirs",)

from dataclasses import dataclass
from pathlib import Path
from typing import Self

from cyclopts import Parameter
from platformdirs import PlatformDirs

# --- [TYPES] ----------------------------------------------------------------------------


@Parameter(parse=False)
@dataclass(frozen=True, slots=True, kw_only=True)
class Folders:
    """Folders of one program, received by each command parameter of this type.

    Nothing creates a folder before something is written into it.

    Attributes:
        config: Settings a person writes.
        data: Files the program needs and cannot make again.
        cache: Files the program can make again.
        state: Files kept from one run to the next, such as a history.
        runtime: Sockets and locks of running processes.
        log: Log and crash files.
        image: Pictures made for a person.
        video: Clips made for a person.
        audio: Sound made for a person.
    """

    config: Path
    data: Path
    cache: Path
    state: Path
    runtime: Path
    log: Path
    image: Path
    video: Path
    audio: Path

    @classmethod
    def of(
        cls, program: str, /, *, output: Path | None = None, config: Path | None = None, data: Path | None = None, cache: Path | None = None, state: Path | None = None, runtime: Path | None = None
    ) -> Self:
        """Returns the folders chosen, `~` expanded, and for each other one the program's own per-user folder of the platform.

        Args:
            program: Name of the program, the last part of each per-user folder.
            output: Folder holding logs, images, video, and audio, each in its own subfolder. Without it, logs go to the per-user log folder and the others under the cache folder.
            config: Folder of settings.
            data: Folder of files that cannot be made again.
            cache: Folder of files that can.
            state: Folder of files kept between runs.
            runtime: Folder of sockets and locks.
        """
        platform = PlatformDirs(program, appauthor=False)
        cached, made = (cache or platform.user_cache_path).expanduser(), None if output is None else output.expanduser()
        return cls(
            config=(config or platform.user_config_path).expanduser(),
            data=(data or platform.user_data_path).expanduser(),
            cache=cached,
            state=(state or platform.user_state_path).expanduser(),
            runtime=(runtime or platform.user_runtime_path).expanduser(),
            log=platform.user_log_path if made is None else made / "log",
            image=(made or cached) / "image",
            video=(made or cached) / "video",
            audio=(made or cached) / "audio",
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Folders"]
