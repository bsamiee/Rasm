"""Asset libraries of the project, the preferences and Blender itself, and importing what they hold."""

from collections.abc import Generator
from datetime import timedelta
from pathlib import Path
from time import monotonic
from typing import Self, TYPE_CHECKING
from urllib.parse import SplitResult, urlsplit
from uuid import UUID

import bpy
from expression import Error, identity, Ok, option
import msgspec

from rasm.blend_files.jobs import FileJob
from rasm.blend_files.libraries import LibraryFile
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.operators import call_operator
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

        def first(root: Path) -> Outcome[Path]:
            """Stops at the asset, so a file nothing can read hides none before it, and answers for each such file where nothing holds the asset."""
            paths = sorted(path for path in root.rglob("*.blend") if not any(part.startswith(".") for part in path.relative_to(root).parts))
            found = next((path for path in paths if held(path).default_value(value=False)), None)
            return Ok(found) if found is not None else accumulated(map(held, paths)).bind(lambda _: Error(Fault.of(Reason.ABSENT, root, member=name)))

        folder = option.of_optional(self.folder).to_result_with(lambda: Fault.of(Reason.ABSENT, self.name, member="local folder"))
        return folder.bind(lambda root: bpy_call(root, first, root).bind(identity)).bind(lambda path: import_block(path, kind, name, self))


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


def import_asset[T: bpy.types.ID](asset: bpy.types.AssetRepresentation, kind: type[T], /, *, timeout: timedelta = timedelta(minutes=2)) -> Outcome[FileJob[T]]:
    """Brings an asset of Blender's asset browser into the open file by the import method it prefers, else its library's.

    An asset of the open file is that data-block. An online one is downloaded first, within `timeout`, which takes a window session.

    Returns:
        The job importing it, or a fault for an asset of another type or one no library here lists.
    """
    name, full_path, local, path = asset.name, asset.full_path, asset.local_id, Path(asset.full_library_path)

    def loading(library: AssetLibrary) -> Generator[None, None, Outcome[T]]:
        deadline = monotonic() + timeout.total_seconds()
        while not path.is_file():
            if monotonic() >= deadline:
                return Error(Fault.of(Reason.UNMET, path, timeout, member="completed asset download"))
            yield
        return import_block(path, kind, name, library)

    def resolving(held: IdReference[T]) -> Generator[None, None, Outcome[T]]:
        yield
        return held.resolve()

    def requested(library: AssetLibrary) -> Outcome[FileJob[T]]:
        job = FileJob(target=path, steps=loading(library))
        if not asset.is_online or path.is_file():
            return Ok(job)
        if bpy.app.background:
            return Error(Fault.of(Reason.UNMET, full_path, member="downloaded asset"))
        return call_operator(bpy.ops.asset.assets_download, {}, override=bpy.context.temp_override(selected_assets=[asset])).map(lambda _: job)

    if isinstance(local, kind):
        return Ok(FileJob(target=path, steps=resolving(IdReference.of(local))))
    if local is not None or not asset.full_library_path:
        return Error(Fault.of(Reason.ABSENT, full_path, member=name))
    return _import_settings(asset).bind(requested)


def _import_settings(asset: bpy.types.AssetRepresentation, /) -> Outcome[AssetLibrary]:
    def owning(library: bpy.types.AssetLibrary) -> Outcome[AssetLibrary]:
        match library.type, library.user_library:
            case (("ESSENTIALS" | "ONLINE_ESSENTIALS"), _):
                return AssetLibrary.essentials()
            case _, (bpy.types.PreferencesAssetLibrary() | bpy.types.ProjectAssetLibrary()) as row:
                return Ok(AssetLibrary.of(row))
            case _:
                return Error(Fault.of(Reason.ABSENT, asset.full_path, member="user_library"))

    preferred = option.of_optional(asset.metadata).filter(lambda data: data.use_preferred_import_method).map(lambda data: data.preferred_import_method).to_optional()
    library = option.of_optional(asset.owner_asset_library).to_result_with(lambda: Fault.of(Reason.ABSENT, asset.full_path, member="owner_asset_library")).bind(owning)
    return library.map(lambda held: held if preferred is None else msgspec.structs.replace(held, import_method=preferred))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AssetLibrary", "asset_libraries", "import_asset"]
