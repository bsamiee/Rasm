"""Snapshots of import context records that survive handler return."""

from pathlib import Path
from typing import Literal, Self, TYPE_CHECKING

import bpy
from expression import Option, option
import msgspec

from rasm.datablocks.ids.references import IdReference

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class ImportItem(msgspec.Struct, frozen=True, kw_only=True):
    """Copied `BlendImportContextItem` metadata holding session handles safe past handler exit."""

    name: str
    kind: "rna_enums.IdTypeItems"
    action: Literal["UNSET", "KEEP_LINKED", "REUSE_LOCAL", "MAKE_LOCAL", "COPY_LOCAL"]
    info: frozenset[str]
    block: Option[IdReference[bpy.types.ID]]
    source: Option[IdReference[bpy.types.Library]]
    sources: tuple[Path, ...]
    override: Option[IdReference[bpy.types.ID]]
    reusable: Option[IdReference[bpy.types.ID]]


class Imported(msgspec.Struct, frozen=True, kw_only=True):
    """Import metadata that outlives a `blend_import_*` handler callback."""

    stage: Literal["INIT", "DONE"]
    options: frozenset[str]
    items: tuple[ImportItem, ...]

    @classmethod
    def of(cls, context: bpy.types.BlendImportContext) -> Self:
        """Copies import context metadata during its handler."""
        return cls(
            stage=context.process_stage,
            options=frozenset(context.options),
            items=tuple(
                ImportItem(
                    name=item.name,
                    kind=item.id_type,
                    action=item.append_action,
                    info=frozenset(item.import_info),
                    block=option.of_optional(item.id).map(IdReference.of),
                    source=option.of_optional(item.source_library).map(IdReference.of),
                    sources=tuple(Path(library.filepath) for library in item.source_libraries),
                    override=option.of_optional(item.library_override_id).map(IdReference.of),
                    reusable=option.of_optional(item.reusable_local_id).map(IdReference.of),
                )
                for item in context.import_items
            ),
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ImportItem", "Imported"]
