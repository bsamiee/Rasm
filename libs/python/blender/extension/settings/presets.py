"""Typed presets over host preset paths with directory-stat listing cache and mtime-keyed record decode cache."""

from collections.abc import Callable, Mapping
from functools import cached_property, lru_cache, partial
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final, overload, Protocol

from bl_operators.presets import AddPresetBase
import bpy
from expression import NOTHING, Ok, Option, option
from expression.extra.result import catch
import msgspec

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import label
from rasm.records.stores import no_clobber_move, RecordFile

from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registries import PresetPath
from ..data.rna.enums import choices, EnumItem, IconedItem

# --- [TYPES] ----------------------------------------------------------------------------

type PresetName = Annotated[str, msgspec.Meta(pattern=r"[^\W_]")]
type DirSignature = tuple[tuple[Path, int, int], ...]
type FileSignature = tuple[Path, int, int, int]


class CachedLookup[K, V](Protocol):
    """Bounded LRU lookup callable exposing cache invalidation."""

    def __call__(self, key: K, /) -> V: ...

    def cache_clear(self) -> None: ...


# --- [MODELS] ---------------------------------------------------------------------------


class Preset[T: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Record type presets under `presets/<extension id>/<key>` of every host preset path, user files overriding stock by stem."""

    # --- [STATE]

    key: Key
    decoder: msgspec.json.Decoder[T]
    stock: Mapping[str, T] = MappingProxyType({})
    validated: Option[Callable[[T], Outcome[T]]] = NOTHING

    # --- [LISTINGS]

    def _subdirectory(self, identity: Identity) -> str:
        """Returns the preset subdirectory every host preset path holds for this key."""
        return f"{identity.manifest.id}/{self.key}"

    def folder(self, identity: Identity) -> Path:
        """Returns the user preset folder under the user scripts folder, which uninstall leaves."""
        return Path(bpy.utils.user_resource("SCRIPTS", path=f"presets/{self._subdirectory(identity)}"))

    def owned(self, identity: Identity, source: T | Path) -> bool:
        """Whether source is a user file, which edits may replace, rename, or delete."""
        return isinstance(source, Path) and source.parent == self.folder(identity)

    def listed(self, identity: Identity) -> Mapping[str, T | Path]:
        """Returns stock records then files by case-folded stem, cached by preset directory mtime/ctime stats."""
        user = self.folder(identity)
        folders = tuple(sorted(map(Path, bpy.utils.preset_paths(self._subdirectory(identity))), key=lambda folder: folder == user))
        return self._list_for(dir_signature(folders))

    @cached_property
    def _list_for(self) -> CachedLookup[DirSignature, Mapping[str, T | Path]]:
        @lru_cache(maxsize=128)
        def listed(signature: DirSignature) -> Mapping[str, T | Path]:
            files = {path.stem: path for folder, _, _ in signature for path in sorted(folder.glob("*.json"))}
            added = sorted(files.keys() - self.stock.keys(), key=lambda stem: (stem.casefold(), stem))
            return MappingProxyType({**{stem: files.get(stem, value) for stem, value in self.stock.items()}, **{stem: files[stem] for stem in added}})

        return listed

    @staticmethod
    def titled(stem: str, source: msgspec.Struct | Path) -> str:
        """Returns the preset label, acronym-preserving title case for stock records and typed filename text for files."""
        return bpy.path.display_name(stem, has_ext=False, title_case=False) if isinstance(source, Path) else label(stem)

    @staticmethod
    def stem_of(name: str) -> str:
        """Returns the file stem the host gives a preset of name."""
        return str(AddPresetBase.as_filename(name))

    @staticmethod
    @overload
    def entries(sources: Mapping[str, msgspec.Struct | Path]) -> tuple[EnumItem, ...]: ...
    @staticmethod
    @overload
    def entries(sources: Mapping[str, msgspec.Struct | Path], *, prefix: tuple[EnumItem | IconedItem, ...]) -> tuple[EnumItem | IconedItem, ...]: ...
    @staticmethod
    def entries(sources: Mapping[str, msgspec.Struct | Path], *, prefix: tuple[EnumItem | IconedItem, ...] = ()) -> tuple[EnumItem | IconedItem, ...]:
        """Returns enum items with a value fixed per stem after supplied native prefix items."""
        return choices((*prefix, *((stem, Preset.titled(stem, value), str(value) if isinstance(value, Path) else "") for stem, value in sources.items())))

    def found(self, identity: Identity, stem: str) -> Outcome[T | Path]:
        """Returns stock preset or file of stem."""
        found: Option[T | Path] = option.of_optional(self.listed(identity).get(stem))
        return found.to_result_with(lambda: Fault.of(Reason.ABSENT, self.folder(identity), member=stem))

    def loaded(self, identity: Identity, stem: str) -> Outcome[T]:
        """Returns the validated preset of stem, stock or mtime-cached file."""
        return self.found(identity, stem).bind(self.read)

    # --- [FILES]

    def read(self, source: T | Path) -> Outcome[T]:
        """Decodes and validates a file using a cache keyed by file identity and timestamps, passing stock records through directly."""
        match source:
            case Path():
                signature = file_signature(source)
                decoded = RecordFile(path=source, decoder=self.decoder).read() if signature is None else self._read_for(signature)
                return decoded.bind(lambda held: self.validated.map(lambda check: check(held)).default_with(lambda: Ok(held)))
            case _:
                return Ok(source)

    @cached_property
    def _read_for(self) -> CachedLookup[FileSignature, Outcome[T]]:
        @lru_cache(maxsize=256)
        def decoded(signature: FileSignature) -> Outcome[T]:
            return RecordFile(path=signature[0], decoder=self.decoder).read()

        return decoded

    def _invalidate(self, path: Path, /) -> Path:
        """Clears cached preset directory and file entries after a write."""
        self._list_for.cache_clear()
        self._read_for.cache_clear()
        return path

    def written(self, target: Path, value: T) -> Outcome[Path]:
        """Writes JSON at target through one atomic commit."""
        return RecordFile(path=target, decoder=self.decoder).written(value).map(self._invalidate)

    def saved(self, identity: Identity, name: str, value: T) -> Outcome[Path]:
        """Creates user preset file under a valid preset name, refusing a name a user file holds."""
        return named_stem(name).bind(lambda stem: RecordFile(path=self.folder(identity) / f"{stem}.json", decoder=self.decoder).written(value, place=no_clobber_move)).map(self._invalidate)

    def renamed(self, source: Path, name: str) -> Outcome[Path]:
        """Moves user preset to a free, valid preset name, refusing a name a user file holds."""

        @catch(exception=OSError)
        def moved(stem: str) -> Path:
            target = source.with_stem(stem)
            no_clobber_move(source, target)
            return target

        return named_stem(name).bind(lambda stem: moved(stem).map_error(partial(Fault.of, Reason.UNWRITABLE, source))).map(self._invalidate)

    def imported(self, identity: Identity, source: Path) -> Outcome[Path]:
        """Copies validated file into user folder."""
        return self.exported(source, (self.folder(identity) / source.name).with_suffix(".json"))

    def exported(self, source: T | Path, target: Path) -> Outcome[Path]:
        """Writes validated file or stock preset to target."""
        return self.read(source).bind(partial(self.written, target))


# --- [OPERATIONS] -----------------------------------------------------------------------


def dir_signature(folders: tuple[Path, ...], /) -> DirSignature:
    """Snapshots `(path, st_mtime_ns, st_ctime_ns)` per preset folder for O(1) listing cache validation."""

    def stat_entry(folder: Path) -> tuple[Path, int, int]:
        try:
            st = folder.stat()
        except OSError:
            return (folder, -1, -1)
        return (folder, st.st_mtime_ns, st.st_ctime_ns)

    return tuple(map(stat_entry, folders))


def file_signature(path: Path, /) -> FileSignature | None:
    """Returns the file identity and timestamps used by the decode cache."""
    return catch(path.stat, exception=OSError)().to_option().map(lambda stat: (path, stat.st_ino, stat.st_mtime_ns, stat.st_ctime_ns)).to_optional()


def named_stem(name: str) -> Outcome[str]:
    """Returns the file stem of a name validated as a preset name."""
    return catch(msgspec.convert, exception=msgspec.ValidationError)(name, PresetName).map(Preset.stem_of).map_error(partial(Fault.of, Reason.INVALID, name))


# --- [COMPOSITION] ----------------------------------------------------------------------

PRESET_PATH: Final = PresetPath()

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PRESET_PATH", "Preset"]
