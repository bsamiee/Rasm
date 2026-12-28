"""Asset libraries of the project, the preferences and Blender itself."""

from functools import partial
from itertools import compress
from pathlib import Path
from typing import Self, TYPE_CHECKING
from urllib.parse import SplitResult, urlsplit
from uuid import UUID

import bpy
from expression import option
from expression.extra.result import catch
import msgspec

from rasm.blend_files.libraries import LibraryFile
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.records.faults import accumulated, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class AssetLibrary(msgspec.Struct, frozen=True, kw_only=True):
    """Folder or online listing of assets and how Blender imports from it, `None` standing for Blender's own choice."""

    name: str
    source: Path | SplitResult
    uuid: UUID | None = None
    import_method: "rna_enums.AssetImportMethodItems | None" = None
    enabled: bool | None = None
    use_relative_path: bool | None = None

    @classmethod
    def of(cls, row: bpy.types.PreferencesAssetLibrary | bpy.types.ProjectAssetLibrary, /) -> Self:
        """Copies a row of the preferences or a project."""
        return cls(
            name=row.name,
            source=urlsplit(row.remote_url) if row.use_remote_url else Path(row.path),
            uuid=UUID(row.uuid) if row.uuid else None,
            import_method=row.import_method,
            enabled=row.enabled,
            use_relative_path=row.use_relative_path,
        )

    @classmethod
    def essentials(cls) -> Outcome[Self]:
        """Returns the library included with Blender, whose assets are packed into the file unless preferences turn packing off."""
        source = Path(bpy.utils.resource_path("LOCAL")) / "datafiles" / "assets"
        return context_member(bpy.context, bpy.types.Preferences).map(
            lambda preferences: cls(name="Essentials", source=source, import_method="APPEND_REUSE" if preferences.experimental.no_data_block_packing else "PACK", use_relative_path=True)
        )

    @property
    def settings(self) -> dict[str, Value]:
        """Import settings the library states, by Blender's member name."""
        stated = (("import_method", self.import_method), ("enabled", self.enabled), ("use_relative_path", self.use_relative_path))
        return {name: value for name, value in stated if value is not None}

    @property
    def folder(self) -> Path | None:
        """Folder on disk, `None` for an online library or a path holding project variables."""
        match self.source:
            case Path() as source if (text := str(source)) and bpy.path.template_escape(text) == text:
                return Path(bpy.path.abspath(text))
            case _:
                return None

    def load[T: bpy.types.ID](self, kind: type[T], name: str, /) -> Outcome[T]:
        """Imports the first asset of that type and name below the folder, by the library's import method."""

        def held(path: Path) -> Outcome[bool]:
            return LibraryFile(path).contents(assets_only=True).map(lambda contents: name in contents.names(kind))

        def first(root: Path, paths: list[Path]) -> Outcome[Path]:
            found = accumulated(map(held, paths)).map(lambda matches: next(compress(paths, matches), None))
            return found.bind(lambda path: option.of_optional(path).to_result_with(lambda: Fault.of(Reason.ABSENT, root, member=name)))

        def listed(root: Path) -> Outcome[Path]:
            return catch(lambda: sorted(root.rglob("*.blend")), exception=OSError)().map_error(partial(Fault.of, Reason.UNREADABLE, root)).bind(partial(first, root))

        folder = option.of_optional(self.folder).to_result_with(lambda: Fault.of(Reason.ABSENT, self.name, member="local folder"))
        return folder.bind(listed).bind(lambda path: import_block(path, kind, name, self))


# --- [OPERATIONS] -----------------------------------------------------------------------


def asset_libraries(context: bpy.types.Context | None = None, /, *, data: bpy.types.BlendData | None = None) -> tuple[AssetLibrary, ...]:
    """Lists the libraries of the preferences, then those of the open project."""
    project = (bpy.data if data is None else data).project
    preferences = context_member(bpy.context if context is None else context, bpy.types.Preferences).to_option()
    return (
        *(AssetLibrary.of(row) for held in preferences.to_list() for row in held.filepaths.asset_libraries if isinstance(row, bpy.types.PreferencesAssetLibrary)),
        *(map(AssetLibrary.of, project.asset_libraries) if project is not None else ()),
    )


def import_block[T: bpy.types.ID](path: Path, kind: type[T], name: str, library: AssetLibrary, /) -> Outcome[T]:
    """Imports one asset of a file as Blender's asset browser does for its library."""
    file, selection = LibraryFile(path), {kind: (name,)}
    method = library.import_method or Descriptor.of(bpy.types.UserAssetLibrary, ("import_method",), bpy.types.EnumProperty).prop.default
    match method:
        case "LINK" | "PACK":
            blocks = file.link(selection, pack=method == "PACK", relative=bool(library.use_relative_path))
        case _:
            blocks = file.append(selection, recursive=True, clear_asset_data=True, reuse_local_id=method == "APPEND_REUSE")
    return blocks.map(lambda held: held[0])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AssetLibrary", "asset_libraries"]
