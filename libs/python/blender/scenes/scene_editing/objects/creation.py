"""Create native objects and manage the datablocks they own."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.extra.result import catch

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.errors import HostReason
from rasm.datablocks.ids.blocks import kept_block, retained
from rasm.datablocks.ids.ownership import Ownership
from rasm.records.faults import Fault, Outcome, typed

# --- [OPERATIONS] -----------------------------------------------------------------------


def spawned(name: str, data: bpy.types.ID | None, collection: bpy.types.Collection, *, configure: Callable[[bpy.types.Object], Outcome[object]] = Ok) -> Outcome[bpy.types.Object]:
    """Creates and configures an object before linking it into the collection."""

    def linked(item: bpy.types.Object) -> Outcome[bpy.types.Object]:
        return catch(collection.objects.link, exception=RuntimeError)(item).map_error(partial(Fault.of, HostReason.REFUSED, collection)).map(lambda _: item)

    return kept_block(catch(bpy.data.objects.new, exception=RuntimeError)(name, data).map_error(partial(Fault.of, HostReason.REFUSED, name)), lambda item: configure(item).bind(lambda _: linked(item)))


def owned_object[D: bpy.types.ID](
    rows: tuple[Ownership[bpy.types.Object], Ownership[D]],
    name: str,
    created: Callable[[], D],
    collection: bpy.types.Collection,
    identity: Identity,
    /,
    *,
    of: Option[bpy.types.ID] = NOTHING,
    slot: Option[int] = NOTHING,
    scope: Option[ExitStack] = NOTHING,
    seeded: Callable[[D], Outcome[D]] = Ok,
) -> Outcome[tuple[bpy.types.Object, D]]:
    """Reuses or builds the owned object of a row, a built object holding new data owned under the data row."""
    held, owner = rows

    with ExitStack() as rollback:

        def built() -> Outcome[bpy.types.Object]:
            return (
                catch(created, exception=RuntimeError)()
                .map_error(partial(Fault.of, HostReason.REFUSED, name))
                .bind(lambda block: owner.owned(identity.manifest.id, block, of=of, filled=seeded, scope=Some(rollback)))
                .bind(lambda block: spawned(name, block, collection))
            )

        return retained(
            held.made(identity.manifest.id, built, of=of, slot=slot, scope=Some(rollback)).bind(lambda item: typed(owner.kind, f"{item!r}.data", item.data).map(lambda block: (item, block))),
            rollback,
            scope,
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["owned_object", "spawned"]
