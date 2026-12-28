"""What an add-on registers from this package."""

from collections.abc import Generator
from contextlib import contextmanager, ExitStack
from functools import partial
from pathlib import Path
from typing import TYPE_CHECKING

import bpy
from expression import Ok, option
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.registration.declarations import Declarations
from rasm.blend_files.assets.libraries import AssetLibrary
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import assigned
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.files import make_folder
from rasm.records.transactions import remove_on_exit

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


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def _listed(library: AssetLibrary, /) -> Generator[Outcome[None]]:
    with ExitStack() as lifetime:

        def listed(folder: Path, preferences: bpy.types.Preferences) -> Outcome[None]:
            rows = preferences.filepaths.asset_libraries
            if any(AssetLibrary.of(row).folder == folder for row in rows if isinstance(row, bpy.types.PreferencesAssetLibrary)):
                return Ok(None)
            created = (
                catch(rows.new, exception=RuntimeError)(name=library.name, directory=str(folder))
                .map_error(partial(Fault.of, BlenderReason.REFUSED, rows))
                .bind(lambda row: option.of_optional(row).to_result_with(lambda: Fault.of(Reason.ABSENT, rows, member=library.name)))
            )
            return remove_on_exit(lifetime, rows.remove, created).bind(lambda row: assigned(row, {(name,): value for name, value in library.settings.items()}))

        folder = option.of_optional(library.folder).to_result_with(lambda: Fault.of(Reason.ABSENT, library.name, member="local folder"))
        yield combined(folder.bind(make_folder), context_member(bpy.context, bpy.types.Preferences)).bind(listed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ExtensionLibrary"]
