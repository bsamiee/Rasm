"""Asset identity, tags and catalog metadata."""

from contextlib import ExitStack
from typing import TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Option, option, Some, try_downcast
from expression.collections import seq
import msgspec

from rasm.blend_files.assets.catalogs import CatalogPath
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import edited
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.transactions import commit

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class AssetMark(msgspec.Struct, frozen=True, kw_only=True):
    """Asset metadata under extension key, omitted text fields leaving existing host metadata in place."""

    key: Identifier
    catalog: CatalogPath
    description: str | None = None
    author: str | None = None
    copyright: str | None = None
    license: str | None = None
    tags: frozenset[str] = frozenset()
    method: Option["rna_enums.AssetImportMethodItems"] = NOTHING

    def __post_init__(self) -> None:
        """Validates catalog path syntax on direct construction."""
        msgspec.convert(self.catalog, CatalogPath)

    @staticmethod
    def key_of(namespace: str, asset: bpy.types.AssetRepresentation) -> Option[Identifier]:
        """Returns the mark key stored on an asset by this extension, `Nothing` if unmarked."""
        return option.of_optional(asset.metadata).bind(lambda data: option.of_optional(try_downcast(str, data.get(namespace))))

    def matches(self, namespace: str, asset: bpy.types.AssetRepresentation, /) -> bool:
        """Whether an asset carries this mark under the supplied namespace."""
        return self.key_of(namespace, asset) == Some(self.key)

    def marked[T: bpy.types.ID](self, namespace: str, block: T, uid: str, /, *, rollback: ExitStack | None = None, preview: bool = True) -> Outcome[T]:
        """Marks block as an asset, requests a preview if absent, and reconciles metadata."""
        with ExitStack() as changes:
            key = namespace
            fresh = block.asset_data is None

            def applied(data: bpy.types.AssetMetaData) -> Outcome[T]:
                def add_tag(name: str) -> None:
                    data.tags.new(name)

                values: dict[str, Value] = {
                    **{name: value for name, value in (("description", self.description), ("author", self.author), ("copyright", self.copyright), ("license", self.license)) if value is not None},
                    "catalog_id": uid,
                    "use_preferred_import_method": self.method.is_some(),
                    **self.method.map(lambda method: {"preferred_import_method": method}).default_value({}),
                }
                if not fresh:
                    tags = tuple(tag.name for tag in data.tags)
                    active = data.active_tag

                    def restore_tags() -> None:
                        seq.iter(data.tags.remove)(tuple(data.tags))
                        seq.iter(add_tag)(tags)
                        data.active_tag = active

                    changes.callback(restore_tags)
                    if key in data:
                        changes.callback(data.__setitem__, key, data[key])
                    else:
                        changes.callback(data.pop, key, None)
                data[key] = self.key
                tags_held = tuple(data.tags)
                seq.iter(data.tags.remove)(tag for tag in tags_held if tag.name not in self.tags)
                seq.iter(add_tag)(sorted(self.tags.difference(tag.name for tag in tags_held)))
                return edited(changes, data, values).map(lambda _: block)

            try:
                if fresh:
                    changes.callback(setattr, block, "use_fake_user", block.use_fake_user)
                    block.asset_mark()
                    changes.callback(block.asset_clear)
                result = option.of_optional(block.asset_data).to_result_with(lambda: Fault.of(Reason.ABSENT, block, member="asset_data")).bind(applied)
                if result.is_ok() and preview and block.preview is None:
                    block.asset_generate_preview()
                return commit(result, changes, option.of_optional(rollback))
            except (ReferenceError, RuntimeError, TypeError) as error:
                return Error(Fault.of(BlenderReason.REFUSED, block, error))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AssetMark"]
