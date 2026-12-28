"""Import-time reconciliation of local IDs claimed by an add-on."""

from collections import defaultdict
from collections.abc import Generator
from contextlib import contextmanager
from typing import Final, TYPE_CHECKING

import bpy
from expression import Ok

from rasm.addons.lifecycle.callbacks import ImportHandler
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import Tier
from rasm.addons.registration.resources import Resource
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.ownership import OwnedIds, OwnershipTag, Persistence
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier

if TYPE_CHECKING:
    from rasm.addons.registration.declarations import Acquisitions

# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def merging(identity: Identity, /) -> Generator[defaultdict[type[bpy.types.ID], list[Identifier]]]:
    rows: defaultdict[type[bpy.types.ID], list[Identifier]] = defaultdict(list)

    def merged(context: bpy.types.BlendImportContext) -> Outcome[None]:
        database = bpy.data
        imported = frozenset(item.id for item in context.import_items if item.id is not None and item.id.library is None)
        kinds = frozenset(kind for block in imported for kind in type(block).__mro__)
        duplicates = tuple(
            (block, keeper)
            for kind, keys in rows.items()
            if kind in kinds
            for local in (tuple((block, mark) for block, mark in OwnershipTag.local(database, identity.manifest.id, kind) if mark.key in keys),)
            for keepers in ({mark: block for block, mark in sorted(local, key=lambda pair: pair[0].session_uid, reverse=True)},)
            for block, mark in local
            if block in imported and block != (keeper := keepers[mark])
        )

        for block, keeper in duplicates:
            block.user_remap(keeper)
        return remove_ids(tuple(dict.fromkeys(block for block, _ in duplicates)), data=database).map(lambda _: None)

    with ImportHandler(handlers=bpy.app.handlers.blend_import_post, body=merged).held(identity):
        yield rows


def ownership_merge(ownership: OwnedIds, identity: Identity, /) -> "Acquisitions":
    """Subscribes a saved single-holder policy to its extension's import merge."""
    if not ownership.single or ownership.persistence is Persistence.RUNTIME:
        return ()

    @contextmanager
    def held() -> Generator[Outcome[None]]:
        rows = MERGES[identity]
        keys = rows[ownership.kind]
        keys.append(ownership.key)
        try:
            yield Ok(None)
        finally:
            keys.remove(ownership.key)
            if not keys:
                del rows[ownership.kind]

    return MERGES, (Tier.APP_HANDLERS, held())


# --- [COMPOSITION] ----------------------------------------------------------------------

MERGES: Final = Resource(made=merging)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
