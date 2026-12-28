"""Typed presets saved as JSON in Blender's preset folders."""

from collections.abc import Callable, Generator, Mapping
from functools import cached_property, lru_cache, partial
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, overload

from bl_operators.presets import AddPresetBase
import bpy
from expression import Ok, Option, option
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items, EnumItem, IconedItem
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import BpyStruct, collection_items
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.files import move, RecordFile
from rasm.records.names import label

# --- [TYPES] ----------------------------------------------------------------------------

type PresetName = Annotated[str, msgspec.Meta(pattern=r"[^\W_]")]
type Revision = tuple[Path, int, int, int, int, int]


class Preset[T: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Record type presets under `presets/<extension id>/<key>` of every host preset path, user files overriding stock by stem.

    `reader` reads a file that may state its record in another form than the decoder's.
    """

    key: Identifier
    decoder: msgspec.json.Decoder[T]
    stock: Mapping[str, T] = MappingProxyType({})
    validated: Callable[[T], Outcome[T]] | None = None
    reader: Callable[[Path], Outcome[T]] | None = None

    # --- [LISTINGS]

    def _subdirectory(self, addon: Addon) -> str:
        return f"{addon.manifest.id}/{self.key}"

    def folder(self, addon: Addon) -> Path:
        """Returns the user preset folder under the user scripts folder, which uninstall leaves."""
        return Path(bpy.utils.user_resource("SCRIPTS", path=f"presets/{self._subdirectory(addon)}"))

    def owned(self, addon: Addon, source: T | Path) -> bool:
        """Whether source is a user file, which edits may replace, rename, or delete."""
        return isinstance(source, Path) and source.parent == self.folder(addon)

    def listed(self, addon: Addon) -> Mapping[str, T | Path]:
        """Returns stock records then files by case-folded stem, a later host path overriding an earlier one."""
        user = self.folder(addon)
        folders = sorted(map(Path, bpy.utils.preset_paths(self._subdirectory(addon))), key=lambda folder: folder == user)
        files = {path.stem: path for folder in folders for path in sorted(folder.glob("*.json"))}
        return MappingProxyType(dict(self.stock) | dict(sorted(files.items(), key=lambda pair: (pair[0].casefold(), pair[0]))))

    @staticmethod
    def titled(stem: str, source: msgspec.Struct | Path) -> str:
        """Returns the preset label, a stock name of several words as written, one word in acronym-preserving title case, and typed filename text for files."""
        return bpy.path.display_name(stem, has_ext=False, title_case=False) if isinstance(source, Path) else stem if " " in stem else label(stem)

    @staticmethod
    def stem_of(name: str) -> str:
        """Normalize a preset filename with Blender's naming rules."""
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
        return enum_items((*prefix, *((stem, Preset.titled(stem, value), str(value) if isinstance(value, Path) else "") for stem, value in sources.items())))

    def found(self, addon: Addon, stem: str) -> Outcome[T | Path]:
        """Resolve the effective preset from disk or the supplied defaults."""
        found: Option[T | Path] = option.of_optional(self.listed(addon).get(stem))
        return found.to_result_with(lambda: Fault.of(Reason.ABSENT, self.folder(addon), member=stem))

    def loaded(self, addon: Addon, stem: str) -> Outcome[T]:
        """Returns the validated preset of stem, stock or mtime-cached file."""
        return self.found(addon, stem).bind(self.read)

    # --- [FILES]

    def read(self, source: T | Path) -> Outcome[T]:
        """Decodes and validates a file using a cache keyed by file identity and timestamps, passing stock records through directly."""
        match source:
            case Path():
                return revision(source).map(self._read_for).default_with(partial(self._opened, source)).bind(self.validated or Ok)
            case _:
                return Ok(source)

    @cached_property
    def _read_for(self) -> Callable[[Revision], Outcome[T]]:
        return lru_cache(maxsize=256)(lambda signature: self._opened(signature[0]))

    def _opened(self, path: Path) -> Outcome[T]:
        return RecordFile(path=path, decoder=self.decoder).read() if self.reader is None else self.reader(path)

    def written(self, target: Path, value: T) -> Outcome[Path]:
        """Writes JSON at target through one atomic commit."""
        return RecordFile(path=target, decoder=self.decoder).write(value)

    def saved(self, addon: Addon, name: str, value: T) -> Outcome[Path]:
        """Creates user preset file under a valid preset name, refusing a name a user file holds."""
        return named_stem(name).bind(lambda stem: RecordFile(path=self.folder(addon) / f"{stem}.json", decoder=self.decoder).write(value, overwrite=False))

    @staticmethod
    def renamed(source: Path, name: str) -> Outcome[Path]:
        """Moves user preset to a free, valid preset name, refusing a name a user file holds."""
        return named_stem(name).bind(lambda stem: move(source, source.with_stem(stem)))

    def imported(self, addon: Addon, source: Path) -> Outcome[Path]:
        """Copies validated file into user folder."""
        return self.exported(source, (self.folder(addon) / source.name).with_suffix(".json"))

    def exported(self, source: T | Path, target: Path) -> Outcome[Path]:
        """Writes validated file or stock preset to target."""
        return self.read(source).bind(partial(self.written, target))


# --- [OPERATIONS] -----------------------------------------------------------------------


def revision(path: Path, /) -> Option[Revision]:
    """File identity and nanosecond metadata for read-through caches."""
    return catch(path.stat, exception=OSError)().to_option().map(lambda stat: (path, stat.st_dev, stat.st_ino, stat.st_size, stat.st_mtime_ns, stat.st_ctime_ns))


def named_stem(name: str) -> Outcome[str]:
    """Returns the file stem of a name validated as a preset name."""
    return catch(msgspec.convert, exception=msgspec.ValidationError)(name, PresetName).map(Preset.stem_of).map_error(partial(Fault.of, Reason.INVALID, name))


def skipped_paths(struct: BpyStruct, incoming: tuple[Snapshot, ...] = ()) -> frozenset[RnaPath]:
    """Returns preset exclusions in live groups and collection rows declared by a preset."""

    def paths(owner: BpyStruct, path: RnaPath) -> Generator[RnaPath]:
        for descriptor in Descriptor.saved(owner):
            prop = descriptor.prop
            slot = (*path, prop.identifier)
            match prop:
                case _ if prop.is_skip_preset:
                    yield slot
                case bpy.types.PointerProperty() if isinstance(group := getattr(owner, prop.identifier), bpy.types.PropertyGroup):
                    yield from paths(group, slot)
                case bpy.types.CollectionProperty():
                    yield from (nested for step, item in collection_items(owner, prop) if isinstance(item, bpy.types.PropertyGroup) for nested in paths(item, (*slot, step)))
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

__all__ = ["Preset"]
