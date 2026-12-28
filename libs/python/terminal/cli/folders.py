"""Folders a program reads and writes."""

__lazy_modules__ = ("platformdirs",)

from collections.abc import Callable, Mapping
from dataclasses import dataclass
from pathlib import Path
from typing import ClassVar, Self

from cyclopts import Parameter
from platformdirs import PlatformDirs, PlatformDirsABC

# --- [TYPES] ----------------------------------------------------------------------------


class _Folder:
    """The folder chosen under its name, else one of the program's own, found when it is read and `~` expanded."""

    def __init__(self, own: Callable[["Folders"], Path], /) -> None:
        self.own = own

    def __set_name__(self, _owner: type, name: str, /) -> None:
        self.name = name

    def __get__(self, folders: "Folders", _owner: type | None = None, /) -> Path:
        return (folders.chosen.get(self.name) or self.own(folders)).expanduser()


@Parameter(parse=False)
@dataclass(frozen=True, slots=True, kw_only=True)
class Folders:
    """Folders of one program, received by each command parameter of this type.

    Nothing creates a folder before something is written into it.

    Attributes:
        program: Name of the program, the last part of each per-user folder.
        chosen: Folders taken in place of the program's own, by the names below.
        config: Settings a person writes, `config.toml` among them.
        data: Files the program needs and cannot make again.
        cache: Files the program can make again.
        state: Files kept from one run to the next, such as a history.
        runtime: Sockets and locks of running processes.
        log: Log and crash files.
        image: Pictures made for a person.
        video: Clips made for a person.
        audio: Sound made for a person.
    """

    program: str
    chosen: Mapping[str, Path]

    config: ClassVar[_Folder] = _Folder(lambda folders: folders.platform.user_config_path)
    data: ClassVar[_Folder] = _Folder(lambda folders: folders.platform.user_data_path)
    cache: ClassVar[_Folder] = _Folder(lambda folders: folders.platform.user_cache_path)
    state: ClassVar[_Folder] = _Folder(lambda folders: folders.platform.user_state_path)
    runtime: ClassVar[_Folder] = _Folder(lambda folders: folders.platform.user_runtime_path)
    log: ClassVar[_Folder] = _Folder(lambda folders: folders.platform.user_log_path)
    image: ClassVar[_Folder] = _Folder(lambda folders: folders.cache / "image")
    video: ClassVar[_Folder] = _Folder(lambda folders: folders.cache / "video")
    audio: ClassVar[_Folder] = _Folder(lambda folders: folders.cache / "audio")

    @property
    def platform(self) -> PlatformDirsABC:
        """The per-user folders the platform gives a program of this name."""
        return PlatformDirs(self.program, appauthor=False)

    @classmethod
    def of(
        cls, program: str, /, *, output: Path | None = None, config: Path | None = None, data: Path | None = None, cache: Path | None = None, state: Path | None = None, runtime: Path | None = None
    ) -> Self:
        """Returns the folders chosen, and for each other one the program's own per-user folder of the platform.

        Args:
            program: Name of the program, the last part of each per-user folder.
            output: Folder holding logs, images, video, and audio, each in its own subfolder. Without it, logs go to the per-user log folder and the others under the cache folder.
            config: Folder of settings.
            data: Folder of files that cannot be made again.
            cache: Folder of files that can.
            state: Folder of files kept between runs.
            runtime: Folder of sockets and locks.
        """
        made = {} if output is None else {kind: output / kind for kind in ("log", "image", "video", "audio")}
        kept = {"config": config, "data": data, "cache": cache, "state": state, "runtime": runtime}
        return cls(program=program, chosen=made | {kind: path for kind, path in kept.items() if path is not None})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Folders"]
