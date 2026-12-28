"""Create native objects and manage the datablocks they own."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.extra.result import catch

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.ids.ownership import Ownership
from rasm.records.faults import Fault, Outcome, typed
from rasm.records.transactions import commit

# --- [OPERATIONS] -----------------------------------------------------------------------


def spawned(name: str, data: bpy.types.ID | None, collection: bpy.types.Collection, *, configure: Callable[[bpy.types.Object], Outcome[object]] = Ok) -> Outcome[bpy.types.Object]:
    """Creates and configures an object before linking it into the collection."""

    def linked(item: bpy.types.Object) -> Outcome[bpy.types.Object]:
        return catch(collection.objects.link, exception=RuntimeError)(item).map_error(partial(Fault.of, BlenderReason.REFUSED, collection)).map(lambda _: item)

    return build_id(
        catch(bpy.data.objects.new, exception=RuntimeError)(name, data).map_error(partial(Fault.of, BlenderReason.REFUSED, name)), lambda item: configure(item).bind(lambda _: linked(item))
    )


def owned_object[D: bpy.types.ID](
    rows: tuple[Ownership[bpy.types.Object], Ownership[D]],
    name: str,
    created: Callable[[], D],
    collection: bpy.types.Collection,
    namespace: str,
    /,
    *,
    of: Option[bpy.types.ID] = NOTHING,
    slot: Option[int] = NOTHING,
    scope: Option[ExitStack] = NOTHING,
    seeded: Callable[[D], Outcome[D]] = Ok,
) -> Outcome[tuple[bpy.types.Object, D]]:
    """Reuses or builds the object a namespace owns under the first row, a built one holding new data owned under the second."""
    held, owner = rows

    with ExitStack() as rollback:

        def built() -> Outcome[bpy.types.Object]:
            return (
                catch(created, exception=RuntimeError)()
                .map_error(partial(Fault.of, BlenderReason.REFUSED, name))
                .bind(lambda block: owner.adopt(namespace, block, source=of, filled=seeded, scope=Some(rollback)))
                .bind(lambda block: spawned(name, block, collection))
            )

        return commit(
            held.acquire(namespace, built, source=of, slot=slot, scope=Some(rollback)).bind(lambda item: typed(owner.kind, f"{item!r}.data", item.data).map(lambda block: (item, block))),
            rollback,
            scope,
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["owned_object", "spawned"]
