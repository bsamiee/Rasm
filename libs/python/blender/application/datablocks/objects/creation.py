"""Objects made with their data, linked where they belong, and found again by what a namespace tagged."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial

import bpy
from expression import Ok
from expression.extra.result import catch

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.ids.ownership import Ownership
from rasm.records.faults import Fault, Outcome, typed
from rasm.records.transactions import commit

# --- [OPERATIONS] -----------------------------------------------------------------------


def create_object(
    name: str, data: bpy.types.ID | None, collection: bpy.types.Collection, *, configure: Callable[[bpy.types.Object], Outcome[object]] = Ok, scope: ExitStack | None = None
) -> Outcome[bpy.types.Object]:
    """Makes an object, configures it, then links it into the collection. A fault or the scope removes it."""

    def placed(item: bpy.types.Object) -> Outcome[bpy.types.Object]:
        return configure(item).bind(lambda _: bpy_call(collection, collection.objects.link, item)).map(lambda _: item)

    return build_id(catch(bpy.data.objects.new, exception=RuntimeError)(name, data).map_error(partial(Fault.of, BlenderReason.REFUSED, name)), placed, scope)


def acquire_object[D: bpy.types.ID](
    owners: tuple[Ownership[bpy.types.Object], Ownership[D]],
    name: str,
    new: Callable[[], D],
    collection: bpy.types.Collection,
    namespace: str,
    /,
    *,
    source: bpy.types.ID | None = None,
    slot: int | None = None,
    fill: Callable[[D], Outcome[D]] = Ok,
    scope: ExitStack | None = None,
) -> Outcome[tuple[bpy.types.Object, D]]:
    """Returns the object held under the first ownership with its data, or makes both and tags the data under the second.

    A held object that was unlinked everywhere goes back into the collection, and one that was moved to another stays there. `fill` writes new data alone.

    Returns:
        The object and its data, a fault where someone gave the object data of another type.
    """
    objects, blocks = owners

    with ExitStack() as rollback:

        def linked(item: bpy.types.Object) -> Outcome[bpy.types.Object]:
            if item.users_collection:
                return Ok(item)
            return bpy_call(collection, collection.objects.link, item).map(lambda _: rollback.callback(collection.objects.unlink, item)).map(lambda _: item)

        def built() -> Outcome[bpy.types.Object]:
            return (
                catch(new, exception=RuntimeError)()
                .map_error(partial(Fault.of, BlenderReason.REFUSED, name))
                .bind(lambda block: blocks.adopt(namespace, block, source=source, fill=fill, scope=rollback))
                .bind(lambda block: create_object(name, block, collection))
            )

        found = objects.acquire(namespace, built, source=source, slot=slot, fill=linked, scope=rollback)
        return commit(found.bind(lambda item: typed(blocks.kind, f"{item!r}.data", item.data).map(lambda block: (item, block))), rollback, scope)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["acquire_object", "create_object"]
