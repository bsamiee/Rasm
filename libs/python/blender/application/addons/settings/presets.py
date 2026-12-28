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
from rasm.datablocks.rna.paths import joined, prefixes
from rasm.datablocks.rna.structs import BpyStruct, collection_items
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.files import move, RecordFile

# --- [TYPES] ----------------------------------------------------------------------------

type PresetName = Annotated[str, msgspec.Meta(pattern=r"[^\W_]")]
type Revision = tuple[Path, int, int, int, int, int]


class Preset[T: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Record type presets under `presets/<extension id>/<key>` of every host preset path, over the stock ones an extension names.

    `decoder` reads a file, a function where files state their record in more forms than one. A user file saved under the name of a stock preset takes its place.
    """

    key: Identifier
    decoder: msgspec.json.Decoder[T] | Callable[[Path], Outcome[T]]
    stock: Mapping[str, T] = MappingProxyType({})
    validated: Callable[[T], Outcome[T]] | None = None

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
        """Returns stock records then files, each under the stem its file has or would have, a later host path overriding an earlier one."""
        user = self.folder(addon)
        folders = sorted(map(Path, bpy.utils.preset_paths(self._subdirectory(addon))), key=lambda folder: folder == user)
        files = {path.stem: path for folder in folders for path in sorted(folder.glob("*.json"))}
        stock = {stem: self.stock[name] for stem, name in self._stems.items()}
        return MappingProxyType(stock | dict(sorted(files.items(), key=lambda pair: (pair[0].casefold(), pair[0]))))

    @cached_property
    def _stems(self) -> Mapping[str, str]:
        return {self.stem_of(name): name for name in self.stock}

    @staticmethod
    def stem_of(name: str) -> str:
        """Normalize a preset filename with Blender's naming rules."""
        return str(AddPresetBase.as_filename(name))

    @overload
    def entries(self, sources: Mapping[str, T | Path]) -> tuple[EnumItem, ...]: ...
    @overload
    def entries(self, sources: Mapping[str, T | Path], *, prefix: tuple[EnumItem | IconedItem, ...]) -> tuple[EnumItem | IconedItem, ...]: ...
    def entries(self, sources: Mapping[str, T | Path], *, prefix: tuple[EnumItem | IconedItem, ...] = ()) -> tuple[EnumItem | IconedItem, ...]:
        """Returns enum items with a value fixed per stem after supplied native prefix items, stock ones under their names as written."""
        return enum_items((*prefix, *((stem, file_label(stem), str(source)) if isinstance(source, Path) else (stem, self._stems[stem], "") for stem, source in sources.items())))

    def found(self, addon: Addon, name: str) -> Outcome[T | Path]:
        """Resolve a preset by its file stem or the name it shows, a user file before the stock one."""
        listed = self.listed(addon)
        found: Option[T | Path] = option.of_optional(listed.get(name, listed.get(self.stem_of(name))))
        return found.to_result_with(lambda: Fault.of(Reason.ABSENT, self.folder(addon), member=name))

    def loaded(self, addon: Addon, name: str) -> Outcome[T]:
        """Returns the validated preset of a stem or name, stock or mtime-cached file."""
        return self.found(addon, name).bind(self.read)

    # --- [FILES]

    def read(self, source: T | Path) -> Outcome[T]:
        """Decodes and validates a file using a cache keyed by file identity and timestamps, passing stock records through directly."""
        match source:
            case Path():
                read = revision(source).map(self._read_for).default_with(partial(self._opened, source))
                return read if self.validated is None else read.bind(self.validated)
            case _:
                return Ok(source)

    @cached_property
    def _read_for(self) -> Callable[[Revision], Outcome[T]]:
        return lru_cache(maxsize=256)(lambda signature: self._opened(signature[0]))

    def _opened(self, path: Path) -> Outcome[T]:
        return RecordFile(path=path, decoder=self.decoder).read() if isinstance(self.decoder, msgspec.json.Decoder) else self.decoder(path)

    @staticmethod
    def written(target: Path, value: msgspec.Struct, *, overwrite: bool = True) -> Outcome[Path]:
        """Writes JSON at target through one atomic commit."""
        return RecordFile[msgspec.Struct](path=target, decoder=msgspec.json.Decoder()).write(value, overwrite=overwrite)

    def saved(self, addon: Addon, name: str, value: T) -> Outcome[Path]:
        """Creates user preset file under a valid preset name, refusing a name a user file holds."""
        return named_stem(name).bind(lambda stem: self.written(self.folder(addon) / f"{stem}.json", value, overwrite=False))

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


def file_label(stem: str, /) -> str:
    """Name a preset file was saved under, as Blender reads it back from the stem."""
    return bpy.path.display_name(stem, has_ext=False, title_case=False)


def named_stem(name: str) -> Outcome[str]:
    """Returns the file stem of a name validated as a preset name."""
    return catch(msgspec.convert, exception=msgspec.ValidationError)(name, PresetName).map(Preset.stem_of).map_error(partial(Fault.of, Reason.INVALID, name))


def skipped_paths(struct: BpyStruct, incoming: tuple[Snapshot, ...] = ()) -> frozenset[str]:
    """Returns preset exclusions in live groups and collection rows declared by a preset."""

    def paths(owner: BpyStruct, path: str) -> Generator[str]:
        for descriptor in Descriptor.saved(owner):
            prop = descriptor.prop
            slot = joined(path, prop.identifier)
            match prop:
                case _ if prop.is_skip_preset:
                    yield slot
                case bpy.types.PointerProperty() if isinstance(group := getattr(owner, prop.identifier), bpy.types.PropertyGroup):
                    yield from paths(group, slot)
                case bpy.types.CollectionProperty():
                    yield from (nested for step, item in collection_items(owner, prop) if isinstance(item, bpy.types.PropertyGroup) for nested in paths(item, joined(slot, step)))
                case _:
                    pass

    live = frozenset(paths(struct, ""))
    passed = {prefix for snapshot in incoming for path in (*snapshot.tree.nodes, *snapshot.values) for prefix in prefixes(path)}
    return live.union(path for path in passed - live for member in Descriptor.resolve(type(struct), path, bpy.types.Property).to_option().to_list() if member.prop.is_skip_preset)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Preset"]
