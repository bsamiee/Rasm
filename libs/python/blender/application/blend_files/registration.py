"""What an add-on registers from this package."""

from collections.abc import Generator
from contextlib import contextmanager, ExitStack
from pathlib import Path
from typing import Annotated, TYPE_CHECKING

import bpy
from expression import Ok, option
from expression.collections import seq
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.registration.declarations import Declarations
from rasm.blend_files.assets.libraries import asset_libraries, AssetLibrary
from rasm.blend_files.assets.publishing import CatalogPath
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.enums import enum_items, EnumItem
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.datablocks.rna.writes import write
from rasm.records.faults import combined, converted_value, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.files import make_folder

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class ExtensionLibrary(msgspec.Struct, frozen=True, kw_only=True):
    """Asset library of an extension, a folder below its user files that Blender's preferences list while it is enabled."""

    name: str
    folder: Identifier
    import_method: "rna_enums.AssetImportMethodItems | None" = None
    enabled: bool = True

    def library(self, addon: Addon, /) -> AssetLibrary:
        """Returns the library, for publishing into it or loading from it."""
        return AssetLibrary(name=self.name, source=addon.folder / "assets" / self.folder, import_method=self.import_method, enabled=self.enabled)

    def declarations(self, addon: Addon, /) -> Declarations:
        """Returns the preferences row as a resource of the registration."""
        return (_listed(self.library(addon)),)


def _folders(context: bpy.types.Context | None, /) -> dict[str, tuple[str, Path]]:
    """Finds the name and folder of each library on disk by its UUID, or by its name where it has none."""
    return {str(library.uuid or library.name): (library.name, folder) for library in asset_libraries(context) if (folder := library.folder) is not None}


def _offered(_owner: BpyStruct, context: bpy.types.Context | None, /) -> tuple[EnumItem, ...]:
    return enum_items((identifier, name, str(folder)) for identifier, (name, folder) in _folders(context).items())


class AssetDestination(bpy.types.PropertyGroup):
    """Where an operator publishes an asset. It fills the catalog it starts from through its `seed`."""

    library: Annotated[str, bpy.props.EnumProperty(name="Library", description="Asset library on this machine", items=_offered)]
    catalog: Annotated[str, bpy.props.StringProperty(name="Catalog", description="Place in the library's catalog tree, with / between its levels")]

    @staticmethod
    def chosen(form: "AssetDestination", /) -> Outcome[tuple[Path, str]]:
        """Returns the folder of the library and the catalog, refusing a library that is gone or a catalog Blender cannot store."""
        found = option.of_optional(_folders(None).get(form.library)).to_result_with(lambda: Fault.of(Reason.ABSENT, "Asset libraries", member=form.library))
        catalog: Outcome[str] = converted_value(CatalogPath, "catalog", form.catalog)
        return combined(found, catalog).map(lambda library, path: (library[1], path))


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def _listed(library: AssetLibrary, /) -> Generator[Outcome[None]]:
    """Holds a row for the library's folder, the one saved with the preferences of an earlier session as the user left it, else a new one."""
    with ExitStack() as lifetime:

        def listed(folder: Path, preferences: bpy.types.Preferences) -> Outcome[None]:
            rows = preferences.filepaths.asset_libraries

            def found() -> tuple[bpy.types.PreferencesAssetLibrary, ...]:
                return tuple(row for row in rows if isinstance(row, bpy.types.PreferencesAssetLibrary) and AssetLibrary.of(row).folder == folder)

            lifetime.callback(lambda: seq.iter(rows.remove)(found()))
            if found():
                return Ok(None)
            created = bpy_call(rows, rows.new, name=library.name, directory=str(folder)).map(option.of_optional)
            return created.bind(lambda row: row.to_result_with(lambda: Fault.of(Reason.ABSENT, rows, member=library.name))).bind(lambda row: write(row, library.settings)).map(lambda _: None)

        folder = option.of_optional(library.folder).to_result_with(lambda: Fault.of(Reason.ABSENT, library.name, member="local folder"))
        yield combined(folder.bind(make_folder), context_member(bpy.context, bpy.types.Preferences)).bind(listed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AssetDestination", "ExtensionLibrary"]
