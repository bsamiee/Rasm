"""Merge of data-blocks an extension owns that a link or append brought in twice."""

from collections import defaultdict
from collections.abc import Generator
from contextlib import contextmanager
from typing import Final, TYPE_CHECKING

import bpy
from expression import Ok

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.lifecycle.resources import Resource
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.ownership import OwnedIds, OwnershipTag, Persistence
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier

if TYPE_CHECKING:
    from rasm.addons.registration.declarations import Declarations

# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def merging(addon: Addon, /) -> Generator[defaultdict[type[bpy.types.ID], list[Identifier]]]:
    rows: defaultdict[type[bpy.types.ID], list[Identifier]] = defaultdict(list)

    def merged(context: bpy.types.BlendImportContext) -> Outcome[None]:
        database = bpy.data
        imported = frozenset(item.id for item in context.import_items if item.id is not None and item.id.library is None)
        kinds = frozenset(kind for block in imported for kind in type(block).__mro__)
        duplicates = tuple(
            (block, keeper)
            for kind, keys in rows.items()
            if kind in kinds
            for local in (tuple((block, mark) for block, mark in OwnershipTag.local(database, addon.manifest.id, kind) if mark.key in keys),)
            for keepers in ({mark: block for block, mark in sorted(local, key=lambda pair: pair[0].session_uid, reverse=True)},)
            for block, mark in local
            if block in imported and block != (keeper := keepers[mark])
        )

        for block, keeper in duplicates:
            block.user_remap(keeper)
        return remove_ids(tuple(dict.fromkeys(block for block, _ in duplicates)), data=database).map(lambda _: None)

    with Handler(bpy.app.handlers.blend_import_post, merged).held(addon):
        yield rows


def merged_imports(ownership: OwnedIds, addon: Addon, /) -> "Declarations":
    """Keep one local data-block per mark after each import, for blocks saved with the file and held once."""
    if not ownership.single or ownership.persistence is Persistence.RUNTIME:
        return ()

    @contextmanager
    def held() -> Generator[Outcome[None]]:
        rows = MERGES[addon]
        keys = rows[ownership.kind]
        keys.append(ownership.key)
        try:
            yield Ok(None)
        finally:
            keys.remove(ownership.key)
            if not keys:
                del rows[ownership.kind]

    return MERGES, held()


# --- [COMPOSITION] ----------------------------------------------------------------------

MERGES: Final = Resource(made=merging)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
