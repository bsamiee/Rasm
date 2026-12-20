"""Typed presets over host preset paths with directory-stat listing cache and mtime-keyed record decode cache."""

from collections.abc import Callable, Generator, Mapping
from functools import cached_property, lru_cache, partial
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, overload

from bl_operators.presets import AddPresetBase
import bpy
from expression import NOTHING, Ok, Option, option
from expression.extra.result import catch
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.collections import collection_rows
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import choices, EnumItem, IconedItem
from rasm.datablocks.rna.paths import RnaPath, Struct
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import label
from rasm.records.stores import no_clobber_move, RecordFile

# --- [TYPES] ----------------------------------------------------------------------------

type PresetName = Annotated[str, msgspec.Meta(pattern=r"[^\W_]")]
type Revision = tuple[Path, int, int, int, int, int]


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
        return MappingProxyType(dict(self.stock) | discovered(tuple(stamp for folder in folders for stamp in revision(folder).to_list())))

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
                check = self.validated.default_value(Ok)
                return revision(source).map(self._read_for).default_with(RecordFile(path=source, decoder=self.decoder).read).bind(check)
            case _:
                return Ok(source)

    @cached_property
    def _read_for(self) -> Callable[[Revision], Outcome[T]]:
        return lru_cache(maxsize=256)(lambda signature: RecordFile(path=signature[0], decoder=self.decoder).read())

    def written(self, target: Path, value: T) -> Outcome[Path]:
        """Writes JSON at target through one atomic commit."""
        return RecordFile(path=target, decoder=self.decoder).written(value)

    def saved(self, identity: Identity, name: str, value: T) -> Outcome[Path]:
        """Creates user preset file under a valid preset name, refusing a name a user file holds."""
        return named_stem(name).bind(lambda stem: RecordFile(path=self.folder(identity) / f"{stem}.json", decoder=self.decoder).written(value, place=no_clobber_move))

    @staticmethod
    def renamed(source: Path, name: str) -> Outcome[Path]:
        """Moves user preset to a free, valid preset name, refusing a name a user file holds."""

        @catch(exception=OSError)
        def moved(stem: str) -> Path:
            target = source.with_stem(stem)
            no_clobber_move(source, target)
            return target

        return named_stem(name).bind(lambda stem: moved(stem).map_error(partial(Fault.of, Reason.UNWRITABLE, source)))

    def imported(self, identity: Identity, source: Path) -> Outcome[Path]:
        """Copies validated file into user folder."""
        return self.exported(source, (self.folder(identity) / source.name).with_suffix(".json"))

    def exported(self, source: T | Path, target: Path) -> Outcome[Path]:
        """Writes validated file or stock preset to target."""
        return self.read(source).bind(partial(self.written, target))


# --- [OPERATIONS] -----------------------------------------------------------------------


def revision(path: Path, /) -> Option[Revision]:
    """File or directory identity and nanosecond metadata for read-through caches."""
    return catch(path.stat, exception=OSError)().to_option().map(lambda stat: (path, stat.st_dev, stat.st_ino, stat.st_size, stat.st_mtime_ns, stat.st_ctime_ns))


@lru_cache(maxsize=128)
def discovered(revisions: tuple[Revision, ...], /) -> dict[str, Path]:
    """Finds preset files in host path precedence, sorted by their case-folded stems."""
    files = {path.stem: path for folder, *_ in revisions for path in sorted(folder.glob("*.json"))}
    return dict(sorted(files.items(), key=lambda pair: (pair[0].casefold(), pair[0])))


def named_stem(name: str) -> Outcome[str]:
    """Returns the file stem of a name validated as a preset name."""
    return catch(msgspec.convert, exception=msgspec.ValidationError)(name, PresetName).map(Preset.stem_of).map_error(partial(Fault.of, Reason.INVALID, name))


def skipped_paths(struct: Struct, incoming: tuple[Snapshot, ...] = ()) -> frozenset[RnaPath]:
    """Returns preset exclusions in live groups and collection rows declared by a preset."""

    def paths(owner: Struct, path: RnaPath) -> Generator[RnaPath]:
        for descriptor in Descriptor.saved(owner):
            prop = descriptor.prop
            slot = (*path, prop.identifier)
            match prop:
                case _ if prop.is_skip_preset:
                    yield slot
                case bpy.types.PointerProperty() if isinstance(group := getattr(owner, prop.identifier), bpy.types.PropertyGroup):
                    yield from paths(group, slot)
                case bpy.types.CollectionProperty():
                    yield from (nested for step, item in collection_rows(owner, prop) if isinstance(item, bpy.types.PropertyGroup) for nested in paths(item, (*slot, step)))
                case _:
                    pass

    live = frozenset(paths(struct, ()))
    prefixes = {
        full[:index]
        for snapshot in incoming
        for owner, captured in snapshot.tree.rows
        for full in (owner, *((*owner, *member) for member, _ in captured.rows))
        for index, step in enumerate(full, 1)
        if isinstance(step, str)
    }
    return live.union(path for path in prefixes - live for member in Descriptor.resolve(type(struct), path, bpy.types.Property).to_option().to_list() if member.prop.is_skip_preset)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Preset", "named_stem", "skipped_paths"]
