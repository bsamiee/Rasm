"""Typed presets over host preset paths with directory-stat listing cache and mtime-keyed record decode cache."""

from collections import OrderedDict
from collections.abc import Callable, Mapping
from functools import partial
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final, overload

from bl_operators.presets import AddPresetBase
import bpy
from expression import NOTHING, Ok, Option, option
from expression.extra.result import catch
import msgspec

from rasm.records import Fault, Outcome, Reason, RecordFile

from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import PresetPath
from ..data.rna.history import label
from ..data.rna.properties import choices, EnumItem, IconedItem
from ..files.sessions import no_clobber_move

# --- [TYPES] ----------------------------------------------------------------------------

type _PresetName = Annotated[str, msgspec.Meta(pattern=r"[^\W_]")]
type _DirSignature = tuple[tuple[Path, int, int], ...]
type _FileSignature = tuple[int, Path, int, int]

# --- [CONSTANTS] ------------------------------------------------------------------------

_MAX_LISTING_CACHE: Final = 128
_MAX_LOADED_CACHE: Final = 256
_LISTING_CACHE: Final[OrderedDict[tuple[int, _DirSignature], Mapping[str, object]]] = OrderedDict()
_LOADED_CACHE: Final[OrderedDict[_FileSignature, object]] = OrderedDict()

# --- [MODELS] ---------------------------------------------------------------------------


class Preset[T: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True):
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
        cache_key = (id(self), _dir_signature(folders))
        cached = _LISTING_CACHE.get(cache_key)
        if cached is not None:
            _LISTING_CACHE.move_to_end(cache_key)
            return cached  # ty: ignore[invalid-return-type]
        files = {path.stem: path for folder in folders for path in sorted(folder.glob("*.json"))}
        added = sorted(files.keys() - self.stock.keys(), key=lambda stem: (stem.casefold(), stem))
        listing: Mapping[str, T | Path] = MappingProxyType({**{stem: files.get(stem, value) for stem, value in self.stock.items()}, **{stem: files[stem] for stem in added}})
        _LISTING_CACHE[cache_key] = listing
        if len(_LISTING_CACHE) > _MAX_LISTING_CACHE:
            _LISTING_CACHE.popitem(last=False)
        return listing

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
        """Decodes and validates a file using an `(mtime_ns, size)` cache, passing stock records through directly."""
        if not isinstance(source, Path):
            return Ok(source)
        signature = _file_signature(id(self), source)
        if signature is not None and signature in _LOADED_CACHE:
            _LOADED_CACHE.move_to_end(signature)
            return Ok(_LOADED_CACHE[signature])  # ty: ignore[invalid-argument-type]
        outcome = RecordFile(path=source, decoder=self.decoder).read().bind(lambda held: self.validated.map(lambda check: check(held)).default_value(Ok(held)))
        if signature is not None:
            match outcome:
                case Ok(value):
                    _LOADED_CACHE[signature] = value
                    if len(_LOADED_CACHE) > _MAX_LOADED_CACHE:
                        _LOADED_CACHE.popitem(last=False)
                case _:
                    pass
        return outcome

    def written(self, target: Path, value: T) -> Outcome[Path]:
        """Writes JSON at target through one atomic commit and invalidates cached listings/loads."""
        result = RecordFile(path=target, decoder=self.decoder).written(value)
        _invalidate_caches()
        return result

    def saved(self, identity: Identity, name: str, value: T) -> Outcome[Path]:
        """Creates user preset file under a valid preset name, refusing a name a user file holds."""
        result = _named(name).bind(lambda stem: RecordFile(path=self.folder(identity) / f"{stem}.json", decoder=self.decoder).written(value, place=no_clobber_move))
        _invalidate_caches()
        return result

    @staticmethod
    def renamed(source: Path, name: str) -> Outcome[Path]:
        """Moves user preset to a free, valid preset name, refusing a name a user file holds."""

        @catch(exception=OSError)
        def moved(stem: str) -> Path:
            target = source.with_stem(stem)
            no_clobber_move(source, target)
            return target

        result = _named(name).bind(lambda stem: moved(stem).map_error(partial(Fault.of, Reason.UNWRITABLE, source)))
        _invalidate_caches()
        return result

    def imported(self, identity: Identity, source: Path) -> Outcome[Path]:
        """Copies validated file into user folder."""
        return self.exported(source, (self.folder(identity) / source.name).with_suffix(".json"))

    def exported(self, source: T | Path, target: Path) -> Outcome[Path]:
        """Writes validated file or stock preset to target."""
        return self.read(source).bind(partial(self.written, target))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _dir_signature(folders: tuple[Path, ...], /) -> _DirSignature:
    """Snapshots `(path, st_mtime_ns, st_ctime_ns)` per preset folder for O(1) listing cache validation."""

    def stat_entry(folder: Path) -> tuple[Path, int, int]:
        try:
            st = folder.stat()
        except OSError:
            return (folder, -1, -1)
        return (folder, st.st_mtime_ns, st.st_ctime_ns)

    return tuple(map(stat_entry, folders))


def _file_signature(preset_id: int, path: Path, /) -> _FileSignature | None:
    """Snapshots `(preset_id, path, st_mtime_ns, st_size)` for a preset file, None when unreadable."""
    try:
        st = path.stat()
    except OSError:
        return None
    return (preset_id, path, st.st_mtime_ns, st.st_size)


def _invalidate_caches() -> None:
    """Clears listing and file caches after any preset write or rename."""
    _LISTING_CACHE.clear()
    _LOADED_CACHE.clear()


def _named(name: str) -> Outcome[str]:
    """Returns the file stem of a name validated as a preset name."""
    return catch(msgspec.convert, exception=msgspec.ValidationError)(name, _PresetName).map(Preset.stem_of).map_error(partial(Fault.of, Reason.INVALID, name))


# --- [COMPOSITION] ----------------------------------------------------------------------

PRESET_PATH: Final = PresetPath()

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PRESET_PATH", "Preset"]
