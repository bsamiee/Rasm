"""Project and preference asset libraries."""

from collections.abc import Generator
from contextlib import contextmanager, ExitStack
from functools import partial
from pathlib import Path
from typing import TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import Tier
from rasm.addons.registration.declarations import Acquisitions
from rasm.datablocks.errors import HostReason
from rasm.datablocks.ids.blocks import tracked
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.edits import assigned
from rasm.datablocks.rna.paths import root_in, rooted
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.files import make_folder

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class UserLibrary(msgspec.Struct, frozen=True, kw_only=True):
    """Scoped local preferences asset library over an extension's asset folder."""

    title: str
    folder: Key
    method: Option["rna_enums.AssetImportMethodItems"] = NOTHING
    enabled: bool = True

    def located(self, identity: Identity) -> Path:
        """Returns library folder under extension user folder."""
        return identity.folder / "assets" / self.folder

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Returns resource acquisition holding the library row."""
        return ((Tier.RESOURCES, self.acquired(identity)),)

    @contextmanager
    def acquired(self, identity: Identity) -> Generator[Outcome[None]]:
        """Holds the extension's asset library row in preferences until release."""
        with ExitStack() as lifetime:

            def held(folder: Path, preferences: bpy.types.Preferences) -> Outcome[None]:
                rows = preferences.filepaths.asset_libraries

                def configured(row: bpy.types.UserAssetLibrary) -> Outcome[None]:
                    return tracked(lifetime, rows.remove, Ok(row)).bind(lambda item: assigned(item, {("enabled",): self.enabled, ("import_method",): self.method.default_value(item.import_method)}))

                return (
                    Ok(None)
                    if any(isinstance(row, bpy.types.PreferencesAssetLibrary) and library_root(row) == Some(folder) for row in rows)
                    else catch(rows.new, exception=RuntimeError)(name=self.title, directory=str(folder))
                    .map_error(partial(Fault.of, HostReason.REFUSED, rows))
                    .bind(lambda row: option.of_optional(row).to_result_with(lambda: Fault.of(Reason.ABSENT, rows, member=self.title)))
                    .bind(configured)
                )

            yield combined(make_folder(self.located(identity)), rooted(bpy.types.Preferences, bpy.context)).bind(held)


# --- [OPERATIONS] -----------------------------------------------------------------------


def asset_libraries(context: bpy.types.Context | None = None, /, *, data: bpy.types.BlendData | None = None) -> tuple[bpy.types.PreferencesAssetLibrary | bpy.types.ProjectAssetLibrary, ...]:
    """Returns native user and project rows, borrowed until the owning preferences or project changes."""
    project = (bpy.data if data is None else data).project
    return (
        *(
            row
            for preferences in root_in(bpy.types.Preferences, bpy.context if context is None else context).to_list()
            for row in preferences.filepaths.asset_libraries
            if isinstance(row, bpy.types.PreferencesAssetLibrary)
        ),
        *(project.asset_libraries if project is not None else ()),
    )


def library_root(row: bpy.types.UserAssetLibrary, /) -> Option[Path]:
    """Returns the disk root of a local library whose native path is already resolved."""
    match row:
        case bpy.types.PreferencesAssetLibrary() | bpy.types.ProjectAssetLibrary() if not row.use_remote_url and row.path:
            raw = row.path
            return Some(Path(bpy.path.abspath(raw))) if bpy.path.template_escape(raw) == raw else NOTHING
        case _:
            return NOTHING


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["UserLibrary", "asset_libraries", "library_root"]
