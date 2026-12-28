"""Finished renders on disk, one folder each, which every open Blender reads and changes without a list they share."""

from collections.abc import Callable, Iterable, Mapping
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from functools import partial
from itertools import islice
import math
import os
from pathlib import Path
from time import monotonic
from types import MappingProxyType
from typing import Annotated, ClassVar

from expression import Error, identity, Ok, Option, option
from expression.extra.result import catch
import msgspec

from rasm.addons.lifecycle.logs import Log
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import accumulated, Fault, Faults, Outcome, Reason
from rasm.records.files import atomic_write, copy_files, make_folder, read_with, RecordFile, remove_folder, Update
from rasm.records.hashes import ContentHash
from rasm.records.locks import with_lock
from rasm.records.names import label
from rasm.render.capture.frames import RenderSource

# --- [TYPES] ----------------------------------------------------------------------------


class RenderOrigin(msgspec.Struct, frozen=True, kw_only=True):
    """When a render finished, and the scene, camera and engine that made it.

    `session` names the scene for as long as its file stays open, so a render from before the file was first saved stays with its scene. It is empty where no open scene is known.
    `version` is the number of the output path it rendered under, `None` for a path without one.
    """

    moment: Annotated[datetime, msgspec.Meta(tz=True)]
    session: str
    blend_file: str
    scene_name: str
    camera_name: str
    engine: str
    version: int | None = None

    def shares_scene(self, other: "RenderOrigin", /) -> bool:
        """Whether the same open scene made both, or the scene of one name in one saved file."""
        return (bool(self.session) and self.session == other.session) or (bool(self.blend_file) and (self.blend_file, self.scene_name) == (other.blend_file, other.scene_name))

    def shares_view(self, other: "RenderOrigin", /) -> bool:
        """Whether one camera of the same scene made both."""
        return self.camera_name == other.camera_name and self.shares_scene(other)


class StoredRender(msgspec.Struct, frozen=True, kw_only=True):
    """Finished render with the encoding of its pixels, where it came from and the note someone wrote on it."""

    key: ContentHash
    picture: ContentHash
    space: str
    raw: RenderSource | None
    sample: SceneFrame | None
    size: tuple[int, int]
    origin: RenderOrigin
    note: str = ""

    @property
    def title(self) -> str:
        """Its note, or its scene, frame and local time."""
        return self.note or self.made

    @property
    def summary(self) -> str:
        """Everything a search finds it by, on one line."""
        (width, height), origin = self.size, self.origin
        return "  ".join(filter(None, (self.note, self.made, origin.camera_name, label(origin.engine.lower()), f"{width}x{height}", Path(origin.blend_file).name)))

    @property
    def made(self) -> str:
        """Its scene, frame and local time."""
        frame = () if self.sample is None else (f"frame {self.sample.frame}",)
        return ", ".join((self.origin.scene_name, *frame, f"{self.origin.moment.astimezone():%Y-%m-%d %H:%M:%S}"))


class RenderFiles(msgspec.Struct, frozen=True):
    """Files of one stored render."""

    decoder: ClassVar[msgspec.json.Decoder[StoredRender]] = msgspec.json.Decoder(StoredRender)
    settings_decoder: ClassVar[msgspec.json.Decoder[Snapshot]] = msgspec.json.Decoder(Snapshot)

    folder: Path

    @property
    def record(self) -> RecordFile[StoredRender]:
        """Record of the render."""
        return RecordFile(path=self.folder / "render.json", decoder=self.decoder)

    @property
    def settings(self) -> RecordFile[Snapshot]:
        """Scene settings it was made with."""
        return RecordFile(path=self.folder / "settings.json", decoder=self.settings_decoder)

    @property
    def frame(self) -> Path:
        """Multilayer file with every pass."""
        return self.folder / "frame.exr"

    @property
    def picture(self) -> Path:
        """Small picture for galleries, in the encoding of the render."""
        return self.folder / "picture.exr"

    @property
    def codes(self) -> Option[Path]:
        """Integer file the render wrote, Nothing where it wrote none."""
        return option.of_optional(next(self.folder.glob("codes.*"), None))

    def keep_frame(self, source: Path, /) -> Outcome[Path]:
        """Takes the multilayer file in."""
        return _linked(source, self.frame)

    def keep_codes(self, source: Path, /) -> Outcome[Path]:
        """Takes the integer file in under its own extension."""
        return _linked(source, self.folder / f"codes{source.suffix}")

    def read(self) -> Outcome[Option[StoredRender]]:
        """Returns the record, Nothing for a folder without one, or an `ABSENT` fault for one whose frame is gone."""
        return self.record.found().filter_with(lambda found: found.is_none() or self.frame.is_file(), lambda _: Fault.of(Reason.ABSENT, self.folder, member=self.frame.name))


class _Listing(msgspec.Struct, frozen=True, kw_only=True):
    """What the folder held at the last look, each record with the time and file number it was read at.

    `settled` says that a second look found the same time. Two changes can share one time, so a look that finds a new one is repeated.
    """

    modified: int | None = None
    settled: bool = False
    checked: float = -math.inf
    entries: Mapping[str, tuple[tuple[int, int], Option[StoredRender]]] = MappingProxyType({})
    renders: tuple[StoredRender, ...] = ()


@dataclass(eq=False, slots=True, kw_only=True)
class StoredRenders:
    """Finished renders under a folder, newest first.

    The folders are the list. A render is added or removed whole, and a note is written into its own record, so no session overwrites what another one stored.
    `changed` receives the keys of renders that are gone, whichever session removed them, and can be called while an editor draws.
    `patience` is the longest wait for another session that stores or notes the same render. A note is refused after it, and a render is stored all the same.
    """

    folder: Path
    log: Log
    changed: Callable[[frozenset[ContentHash]], object]
    interval: float = 1.0
    patience: timedelta = timedelta(seconds=2)
    _listing: _Listing = field(default_factory=_Listing, init=False)

    # --- [READS]

    @property
    def renders(self) -> tuple[StoredRender, ...]:
        """Renders on disk, looked for again once `interval` seconds have passed."""
        return self._looked() if monotonic() - self._listing.checked >= self.interval else self._listing.renders

    def get(self, key: ContentHash, /) -> Option[StoredRender]:
        """Returns the render under a key, Nothing once it is removed."""
        return option.of_optional(next((render for render in self.renders if render.key == key), None))

    def before(self, shown: StoredRender, /) -> Option[StoredRender]:
        """Returns the last render one camera of the same scene made before this one."""
        return option.of_optional(next((render for render in self.renders if render.origin.moment < shown.origin.moment and render.origin.shares_view(shown.origin)), None))

    def latest(self, scene: RenderOrigin, /) -> tuple[StoredRender, ...]:
        """Returns the last render of each camera of a scene, by camera name."""
        views = {render.origin.camera_name: render for render in reversed(self.renders) if render.origin.shares_scene(scene)}
        return tuple(views[name] for name in sorted(views))

    def files(self, key: ContentHash, /) -> RenderFiles:
        """Returns where the files of a render are."""
        return RenderFiles(self.folder / key.hex())

    def _looked(self) -> tuple[StoredRender, ...]:
        prior = self._listing

        def held(name: str) -> Option[tuple[str, tuple[tuple[int, int], Option[StoredRender]]]]:
            files, known = RenderFiles(self.folder / name), prior.entries.get(name)

            def entry(found: os.stat_result) -> tuple[str, tuple[tuple[int, int], Option[StoredRender]]]:
                stamp = found.st_mtime_ns, found.st_ino
                return name, known if known is not None and known[0] == stamp else (stamp, self.log.to_option(files.read()).bind(identity))

            return catch(files.record.path.stat, exception=OSError)().to_option().map(entry)

        def listed(modified: int | None, names: Iterable[str]) -> _Listing:
            entries = dict(entry for name in names for entry in held(name).to_list())
            renders = sorted((render for _, found in entries.values() for render in found.to_list()), key=lambda render: (render.origin.moment, render.key), reverse=True)
            return _Listing(modified=modified, settled=modified == prior.modified, checked=monotonic(), entries=entries, renders=tuple(renders))

        def look(folder: Path) -> _Listing:
            modified = folder.stat().st_mtime_ns
            if prior.settled and modified == prior.modified:
                return msgspec.structs.replace(prior, checked=monotonic())
            with os.scandir(folder) as found:
                return listed(modified, tuple(entry.name for entry in found if not entry.name.startswith(".") and entry.is_dir()))

        match read_with(look, self.folder):
            case Ok(listing):
                self._listing = listing
            case Error((Fault(cause=FileNotFoundError()),)):
                self._listing = listed(None, ())
            case refused:
                self.log.faults(refused)
                self._listing = msgspec.structs.replace(prior, checked=monotonic())
        renders = self._listing.renders
        if renders != prior.renders:
            self.changed(frozenset(render.key for render in prior.renders) - {render.key for render in renders})
        return renders

    def _looked_again(self) -> tuple[StoredRender, ...]:
        self._listing = msgspec.structs.replace(self._listing, settled=False)
        return self._looked()

    # --- [WRITES]

    def add(self, render: StoredRender, fill: Callable[[RenderFiles], Outcome[object]], /) -> Outcome[StoredRender]:
        """Stores a render whole with the files `fill` writes. They replace those of a render under the same key, whose note stays."""

        def stored() -> Outcome[StoredRender]:
            held = self.files(render.key).read().to_option().bind(identity)
            noted = held.map(lambda prior: msgspec.structs.replace(render, note=prior.note)).default_value(render)

            def written(stage: Path) -> Outcome[object]:
                files = RenderFiles(stage)
                return make_folder(stage).bind(lambda _: fill(files)).bind(lambda _: files.record.write(noted))

            return atomic_write(self.files(render.key).folder, written).map(lambda _: noted)

        added = with_lock(self._lock(render.key), lambda: Ok(stored()), timeout=self.patience).default_with(lambda _: stored())
        self._looked_again()
        return added

    def annotate(self, key: ContentHash, note: str, /) -> Outcome[StoredRender]:
        """Writes the note of a render, which keeps it from being trimmed.

        Returns:
            Ok(render with its note), `ABSENT` for one that is gone, or `LOCKED` while another Blender stores or notes it.
        """
        files = self.files(key)

        def touched(update: Update[StoredRender]) -> Outcome[StoredRender]:
            """Changes the time of the folder that other sessions look at."""
            return catch(os.utime, exception=OSError)(self.folder).map(lambda _: update.after).map_error(partial(Fault.of, Reason.UNWRITABLE, self.folder))

        def noted() -> Outcome[StoredRender]:
            return files.record.update(lambda held: Ok(msgspec.structs.replace(held, note=note)), timeout=self.patience).bind(touched)

        def told(faults: Faults) -> Faults:
            return Fault.of(Reason.ABSENT, self.folder, member=files.folder.name) if any(isinstance(fault.cause, FileNotFoundError) for fault in faults) else faults

        annotated = with_lock(self._lock(key), noted, timeout=self.patience).map_error(told)
        self._looked_again()
        return annotated

    def _lock(self, key: ContentHash, /) -> Path:
        """Names the lock of a render, outside the folder that storing it again replaces. Renders share sixteen, so none is left behind for each."""
        return self.folder / f".{key.hex()[0]}.lock"

    def remove(self, keys: Iterable[ContentHash], /) -> Outcome[None]:
        """Removes renders with their files, those already gone included."""
        removed = accumulated(remove_folder(self.files(key).folder) for key in keys)
        self._looked_again()
        return removed.map(lambda _: None)

    def trim(self, capacity: int, scene: RenderOrigin, /) -> Outcome[None]:
        """Removes the oldest renders without a note past a number of them. The last render of each camera of `scene` stays with the one before it, however many cameras there are."""
        unnoted = tuple(render for render in self._looked_again() if not render.note)
        kept = {held.key for render in self.latest(scene) for held in (render, *self.before(render).to_list())}
        return self.remove(tuple(render.key for render in islice(unnoted, capacity, None) if render.key not in kept))

    def clear(self) -> Outcome[int]:
        """Removes the folder with everything in it, files no render lists included, and returns the bytes that frees."""

        def size(folder: Path) -> int:
            return sum((parent / name).stat().st_size for parent, _, names in folder.walk() for name in names)

        cleared = read_with(size, self.folder).bind(lambda freed: remove_folder(self.folder).map(lambda _: freed))
        self._looked_again()
        return cleared


# --- [OPERATIONS] -----------------------------------------------------------------------


def _linked(source: Path, target: Path, /) -> Outcome[Path]:
    """Gives a file a second name, or copies it to a drive that takes none."""
    return catch(target.hardlink_to, exception=OSError)(source).map(lambda _: target).or_else_with(lambda _: copy_files(((source, target),)).map(lambda _: target))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RenderFiles", "RenderOrigin", "StoredRender", "StoredRenders"]
