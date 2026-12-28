"""Asset metadata written onto data-blocks."""

from contextlib import ExitStack
from typing import TYPE_CHECKING
from uuid import UUID

import bpy
from expression import Error, option, try_downcast
from expression.collections import seq
import msgspec

from rasm.blend_files.assets.catalogs import CatalogFile, CatalogPath
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import edited
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.transactions import commit

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class AssetMetadata(msgspec.Struct, frozen=True, kw_only=True):
    """Catalog, credits, tags and import method of an asset. A text left at `None` keeps what the data-block already states.

    `catalog` is a path in the catalog tree, or the UUID of one of several catalogs at a path. `key` names the asset for the tool that made it, under the tool's namespace.
    """

    catalog: CatalogPath | UUID
    key: Identifier | None = None
    description: str | None = None
    author: str | None = None
    copyright: str | None = None
    license: str | None = None
    tags: frozenset[str] = frozenset()
    preferred_import_method: "rna_enums.AssetImportMethodItems | None" = None

    def __post_init__(self) -> None:
        """Refuses a catalog path Blender cannot store."""
        if isinstance(self.catalog, str):
            msgspec.convert(self.catalog, CatalogPath)

    @staticmethod
    def key_of(asset: bpy.types.AssetRepresentation, namespace: str, /) -> str | None:
        """Returns the key a tool gave an asset, `None` for an asset of any other."""
        return None if asset.metadata is None else try_downcast(str, asset.metadata.get(namespace))

    def mark[T: bpy.types.ID](self, block: T, catalogs: CatalogFile, /, *, namespace: str, scope: ExitStack | None = None, preview: bool = True) -> Outcome[T]:
        """Marks a data-block as an asset filed in one of `catalogs`, or changes the metadata it holds, until `scope` closes when given. `preview` renders one where none is held."""
        return catalogs.find(self.catalog).bind(lambda catalog: self._marked(block, str(catalog.uuid), namespace, scope, preview=preview))

    def _marked[T: bpy.types.ID](self, block: T, catalog_id: str, namespace: str, scope: ExitStack | None, /, *, preview: bool) -> Outcome[T]:
        texts = (("description", self.description), ("author", self.author), ("copyright", self.copyright), ("license", self.license))
        method = self.preferred_import_method
        values: dict[str, Value] = {
            **{name: value for name, value in texts if value is not None},
            "catalog_id": catalog_id,
            "use_preferred_import_method": method is not None,
            **({"preferred_import_method": method} if method is not None else {}),
        }

        with ExitStack() as changes:

            def filed(data: bpy.types.AssetMetaData) -> Outcome[T]:
                self._labeled(data, namespace, changes)
                return edited(changes, data, values).map(lambda _: block)

            try:
                if block.asset_data is None:
                    changes.callback(setattr, block, "use_fake_user", block.use_fake_user)
                    block.asset_mark()
                    changes.callback(block.asset_clear)
                result = option.of_optional(block.asset_data).to_result_with(lambda: Fault.of(Reason.ABSENT, block, member="asset_data")).bind(filed)
                if result.is_ok() and preview and block.preview is None:
                    block.asset_generate_preview()
                return commit(result, changes, option.of_optional(scope))
            except (ReferenceError, RuntimeError, TypeError) as error:
                return Error(Fault.of(BlenderReason.REFUSED, block, error))

    def _labeled(self, data: bpy.types.AssetMetaData, namespace: str, changes: ExitStack, /) -> None:
        """Writes the tags and key, which are no RNA members, and puts back the ones they replace when `changes` unwinds."""
        held, active = tuple(tag.name for tag in data.tags), data.active_tag

        def tagged(name: str) -> None:
            data.tags.new(name)

        def restored() -> None:
            seq.iter(data.tags.remove)(tuple(data.tags))
            seq.iter(tagged)(held)
            data.active_tag = active

        changes.callback(restored)
        seq.iter(data.tags.remove)(tag for tag in tuple(data.tags) if tag.name not in self.tags)
        seq.iter(tagged)(sorted(self.tags.difference(held)))
        if self.key is not None:
            if namespace in data:
                changes.callback(data.__setitem__, namespace, data[namespace])
            else:
                changes.callback(data.pop, namespace, None)
            data[namespace] = self.key


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AssetMetadata"]
