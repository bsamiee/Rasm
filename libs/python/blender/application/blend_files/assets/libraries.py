"""Asset libraries of the project, the preferences and Blender itself, and importing what they hold."""

from collections.abc import Generator
from datetime import timedelta
from functools import partial
from pathlib import Path
from time import monotonic
from typing import Self, TYPE_CHECKING
from urllib.parse import SplitResult, urlsplit
from uuid import UUID

import bpy
from expression import Error, Ok, option
from expression.extra.result import catch
import msgspec

from rasm.blend_files.libraries import LibraryFile
from rasm.blend_files.paths import visible_files
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.values import Value
from rasm.records.faults import Fault, Outcome, present, Reason
from rasm.records.progress import continued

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

    def files(self) -> Outcome[tuple[Path, ...]]:
        """Lists the .blend files below the folder, without those a write in progress holds, or answers a fault for a library without a folder on disk."""
        folder = present(self.name, "local folder", option.of_optional(self.folder).filter(Path.is_dir))
        return folder.bind(lambda root: catch(lambda: tuple(sorted(visible_files(root, "*.blend"))), exception=OSError)().map_error(partial(Fault.of, Reason.UNREADABLE, root)))

    def load[T: bpy.types.ID](self, kind: type[T], name: str, /) -> Outcome[T]:
        """Imports the first asset of that type and name below the folder, by the library's import method."""

        def first(paths: tuple[Path, ...]) -> Outcome[Path]:
            """Stops at the asset, so a file nothing can read hides none before it, and answers for each such file where nothing holds the asset."""
            unread: list[Fault] = []
            for path in paths:
                match LibraryFile(path).contents(assets_only=True):
                    case Ok(contents) if name in contents.names(kind):
                        return Ok(path)
                    case answer:
                        unread.extend(answer.swap().default_value(()))
            fault, *others = (*unread, *Fault.of(Reason.ABSENT, self.folder, member=name))
            return Error((fault, *others))

        return self.files().bind(first).bind(lambda path: import_block(path, kind, name, self))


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
    method = library.import_method or Descriptor.of(bpy.types.UserAssetLibrary, "import_method", bpy.types.EnumProperty).prop.default
    match method:
        case "LINK" | "PACK":
            blocks = file.link(selection, pack=method == "PACK", relative=bool(library.use_relative_path))
        case _:
            blocks = file.append(selection, recursive=True, clear_asset_data=True, reuse_local_id=method == "APPEND_REUSE")
    return blocks.map(lambda held: held[0])


def import_asset[T: bpy.types.ID](asset: bpy.types.AssetRepresentation, kind: type[T], /, *, timeout: timedelta = timedelta(minutes=2)) -> Generator[float, None, Outcome[T]]:
    """Brings an asset of Blender's asset browser into the open file by the import method it prefers, else its library's.

    An asset of the open file is that data-block. An online one is downloaded first, within `timeout`, which takes a window session, as Blender downloads while its event loop runs.

    Returns:
        The data-block, or a fault for an asset of another type or one no library here lists.

    Yields:
        0 while a download is under way.
    """
    name, full_path, local, path = asset.name, asset.full_path, asset.local_id, Path(asset.full_library_path)

    def imported(library: AssetLibrary) -> Generator[float, None, Outcome[T]]:
        if asset.is_online and not path.is_file():
            if bpy.app.background:
                return Error(Fault.of(Reason.UNMET, full_path, member="downloaded asset"))
            requested = call_operator(bpy.ops.asset.assets_download, {}, override=bpy.context.temp_override(selected_assets=[asset]))
            if isinstance(requested, Error):
                return requested
            deadline = monotonic() + timeout.total_seconds()
            while not path.is_file():
                if monotonic() >= deadline:
                    return Error(Fault.of(Reason.UNMET, path, timeout, member="completed asset download"))
                yield 0.0
        return import_block(path, kind, name, library)

    if isinstance(local, kind):
        return Ok(local)
    if local is not None or not asset.full_library_path:
        return Error(Fault.of(Reason.ABSENT, full_path, member=name))
    return (yield from continued(_import_settings(asset), imported))


def _import_settings(asset: bpy.types.AssetRepresentation, /) -> Outcome[AssetLibrary]:
    held: Outcome[AssetLibrary]
    match asset.owner_asset_library:
        case bpy.types.AssetLibrary(type="ESSENTIALS" | "ONLINE_ESSENTIALS"):
            held = AssetLibrary.essentials()
        case bpy.types.AssetLibrary(user_library=bpy.types.PreferencesAssetLibrary() | bpy.types.ProjectAssetLibrary() as row):
            held = Ok(AssetLibrary.of(row))
        case _:
            held = Error(Fault.of(Reason.ABSENT, asset.full_path, member="user_library"))
    preferred = asset.metadata.preferred_import_method if asset.metadata is not None and asset.metadata.use_preferred_import_method else None
    return held.map(lambda library: library if preferred is None else msgspec.structs.replace(library, import_method=preferred))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AssetLibrary", "asset_libraries", "import_asset"]
