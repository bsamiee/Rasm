"""Typed presets saved as JSON in Blender's preset folders."""

from collections.abc import Callable, Generator, Mapping
from contextlib import nullcontext
from functools import cached_property, partial
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final, TypeIs

from bl_operators.presets import AddPresetBase
import bpy
from expression import Ok, Option, option
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.registration.declarations import Declarations
from rasm.addons.registration.registries import PresetPath
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items, EnumItem
from rasm.datablocks.rna.paths import joined, prefixes
from rasm.datablocks.rna.structs import BpyStruct, collection_items
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import combined, Fault, Outcome, present, Reason
from rasm.records.fields import Identifier
from rasm.records.files import move, RecordFile, remove_file

# --- [TYPES] ----------------------------------------------------------------------------

type PresetName = Annotated[str, msgspec.Meta(pattern=r"[^\W_]")]
type Entries[T] = tuple[tuple[EnumItem, Outcome[T], bool], ...]
type Listed[T] = tuple[object, Entries[T]]


class Preset[T: msgspec.Struct](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Presets saved as JSON files under `presets/<extension id>/<key>` of every host preset path, over the stock ones an extension names.

    `decoder` reads a file, a function where files state their record in more forms than one or are checked further.
    A user file saved under the name of a stock preset takes its place.
    """

    key: Identifier
    decoder: msgspec.json.Decoder[T] | Callable[[Path], Outcome[T]]
    stock: Mapping[str, T] = MappingProxyType({})

    @staticmethod
    def declarations(_addon: Addon, /) -> Declarations:
        """Acquires the preset folders and the presets already read."""
        return PresetPath(), _LISTED

    # --- [READS]

    def folder(self, addon: Addon) -> Path:
        """Returns the user preset folder under the user scripts folder, which uninstall leaves."""
        return Path(bpy.utils.user_resource("SCRIPTS", path=f"presets/{self._subdirectory(addon)}"))

    def entries(self, addon: Addon, /) -> Entries[T]:
        """Returns each preset with its enum item, its value or why its file cannot be read, and whether the file is the user's.

        Files are read once, and again after an edit or a file load.
        """
        lists = _LISTED.get(addon).default_value({})
        if (listed := lists.get(self.slot)) is not None and _lists(listed, self):
            return listed[1]
        sources, user = self._sources(addon), self.folder(addon)
        items = enum_items((stem, file_label(stem), str(source)) if isinstance(source, Path) else (stem, self._stems[stem], "") for stem, source in sources.items())
        entries = tuple((item, self._read(source), isinstance(source, Path) and source.parent == user) for item in items if (source := sources.get(item[0])) is not None)
        lists[self.slot] = self.slot[1], entries
        return entries

    def holder(self, addon: Addon, name: str, /) -> Option[tuple[str, bool]]:
        """Returns the stem of the preset whose file a typed name would take, letter case aside, and whether it is the user's."""
        wanted = _stem_of(name).casefold()
        return option.of_optional(next(((item[0], owned) for item, _, owned in self.entries(addon) if item[0].casefold() == wanted), None))

    def loaded(self, addon: Addon, name: str) -> Outcome[T]:
        """Reads the preset of a file stem or the name it shows, a user file before the stock one."""
        sources = self._sources(addon)
        return present(self.folder(addon), name, sources.get(name, sources.get(_stem_of(name)))).bind(self._read)

    # --- [EDITS]

    def saved(self, addon: Addon, name: str, value: T, *, replace: bool = False) -> Outcome[Path]:
        """Writes a user preset under a name, refusing one a user file holds unless that is replaced."""
        return self._edited(addon, _named_stem(name).bind(lambda stem: _written(self.folder(addon) / f"{stem}.json", value, overwrite=replace)))

    def renamed(self, addon: Addon, stem: str, name: str) -> Outcome[Path]:
        """Moves a user preset to another name, refusing one a user file holds."""
        return self._edited(addon, combined(self._user_file(addon, stem), _named_stem(name)).bind(lambda source, free: move(source, source.with_stem(free))))

    def removed(self, addon: Addon, stem: str) -> Outcome[Path]:
        """Deletes a user preset, which brings back a stock one of its name."""
        return self._edited(addon, self._user_file(addon, stem).bind(remove_file))

    def imported(self, addon: Addon, source: Path) -> Outcome[Path]:
        """Copies a file that can be read into the user's presets."""
        return self._edited(addon, self._read(source).bind(partial(_written, (self.folder(addon) / source.name).with_suffix(".json"))))

    def exported(self, addon: Addon, name: str, target: Path) -> Outcome[Path]:
        """Writes a preset to a file."""
        return self.loaded(addon, name).bind(partial(_written, target))

    # --- [SOURCES]

    @property
    def slot(self) -> tuple[Identifier, object]:
        """Key with the record type of the presets, or the function reading them."""
        return self.key, self.decoder.type if isinstance(self.decoder, msgspec.json.Decoder) else getattr(self.decoder, "__code__", self.decoder)

    @cached_property
    def _stems(self) -> Mapping[str, str]:
        return {_stem_of(name): name for name in self.stock}

    def _subdirectory(self, addon: Addon) -> str:
        return f"{addon.manifest.id}/{self.key}"

    def _sources(self, addon: Addon) -> Mapping[str, T | Path]:
        """Returns stock records then files, each under the stem its file has or would have, a later host path overriding an earlier one."""
        user = self.folder(addon)
        folders = sorted(map(Path, bpy.utils.preset_paths(self._subdirectory(addon))), key=lambda folder: folder == user)
        files = {path.stem: path for folder in folders for path in sorted(folder.glob("*.json"))}
        stock = {stem: self.stock[name] for stem, name in self._stems.items()}
        return stock | dict(sorted(files.items(), key=lambda pair: (pair[0].casefold(), pair[0])))

    def _read(self, source: T | Path) -> Outcome[T]:
        match source:
            case Path():
                return RecordFile(path=source, decoder=self.decoder).read() if isinstance(self.decoder, msgspec.json.Decoder) else self.decoder(source)
            case _:
                return Ok(source)

    def _user_file(self, addon: Addon, stem: str) -> Outcome[Path]:
        file = self.folder(addon) / f"{stem}.json"
        return present(file.parent, stem, file if file.is_file() else None)

    def _edited[R](self, addon: Addon, result: Outcome[R]) -> Outcome[R]:
        """Has the presets read again."""
        for lists in _LISTED.get(addon).to_list():
            lists.pop(self.slot, None)
        return result


# --- [OPERATIONS] -----------------------------------------------------------------------


def file_label(stem: str, /) -> str:
    """Name a preset file was saved under, as Blender reads it back from the stem."""
    return bpy.path.display_name(stem, has_ext=False, title_case=False)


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
    passed = {prefix for snapshot in incoming for path in snapshot.values for prefix in prefixes(path)}
    return live.union(path for path in passed - live for member in Descriptor.resolve(type(struct), path, bpy.types.Property).to_option().to_list() if member.prop.is_skip_preset)


def _stem_of(name: str, /) -> str:
    """Normalizes a preset filename with Blender's naming rules."""
    return str(AddPresetBase.as_filename(name))


def _named_stem(name: str, /) -> Outcome[str]:
    """Returns the file stem of a name validated as a preset name."""
    return catch(msgspec.convert, exception=msgspec.ValidationError)(name, PresetName).map(_stem_of).map_error(partial(Fault.of, Reason.INVALID, name))


def _written(target: Path, value: msgspec.Struct, *, overwrite: bool = True) -> Outcome[Path]:
    """Writes a preset with the items of each mapping in the order the record holds them, as that can be the order effects run in."""
    return RecordFile[msgspec.Struct](path=target, decoder=msgspec.json.Decoder(), encoder=msgspec.json.encode).write(value, overwrite=overwrite)


def _lists[T: msgspec.Struct](listed: Listed[msgspec.Struct], preset: Preset[T], /) -> TypeIs[Listed[T]]:
    return listed[0] == preset.slot[1]


# --- [COMPOSITION] ----------------------------------------------------------------------

_LISTED: Final = Resource[dict[tuple[Identifier, object], Listed[msgspec.Struct]]](made=lambda _: nullcontext({}), renewed=lambda _: {})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Preset"]
