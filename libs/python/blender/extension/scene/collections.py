"""Collection membership, Blender 5.4 Outliner sort order (`sort_index` and `parented_sort_index`), placement, instancing, and lifetimes."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import cache, partial, reduce
from itertools import chain, starmap, takewhile
from typing import Self, TypeIs

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import Block, seq
from expression.extra.result import catch
from idprop.types import IDPropertyGroup
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.trees import reached

from ..data.ids.ownership import copied_block, kept_block, released, retained, tracked
from ..data.rna.descriptors import Descriptor, written
from ..data.rna.paths import Struct
from ..data.rna.snapshots import Snapshot
from ..errors import HostReason

# --- [TYPES] ----------------------------------------------------------------------------

type Member = bpy.types.Object | bpy.types.Collection

# --- [MODELS] ---------------------------------------------------------------------------


class CollectionOrder(msgspec.Struct, frozen=True, kw_only=True):
    """Blender 5.4 Outliner ordering indices for a collection entry (`CollectionObject` or `CollectionChild`)."""

    sort_index: int
    parented_sort_index: Option[int] = NOTHING

    @classmethod
    def of(cls, entry: bpy.types.CollectionObject | bpy.types.CollectionChild, /) -> Self:
        """Reads `sort_index` and, for `CollectionObject`, `parented_sort_index`."""
        match entry:
            case bpy.types.CollectionObject():
                return cls(sort_index=entry.sort_index, parented_sort_index=Some(entry.parented_sort_index))
            case _:
                return cls(sort_index=entry.sort_index)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [WALKS]


def walked(root: bpy.types.LayerCollection) -> Block[tuple[bpy.types.LayerCollection, tuple[bpy.types.LayerCollection, ...]]]:
    """Returns layer tree in preorder, each node with ancestors root first."""

    def children(path: tuple[bpy.types.LayerCollection, tuple[bpy.types.LayerCollection, ...]]) -> tuple[tuple[bpy.types.LayerCollection, tuple[bpy.types.LayerCollection, ...]], ...]:
        node, ancestors = path
        return tuple((child, (*ancestors, node)) for child in node.children)

    return reached(((root, ()),), children)


# --- [MEMBERSHIP]


def collection_entries(collection: bpy.types.Collection) -> dict[Member, bpy.types.CollectionObject | bpy.types.CollectionChild]:
    """Returns the entry of each member by member, children before objects."""
    return dict[Member, bpy.types.CollectionObject | bpy.types.CollectionChild](chain(zip(collection.children, collection.collection_children), zip(collection.objects, collection.collection_objects)))


def order_of(collection: bpy.types.Collection, /) -> dict[Member, CollectionOrder]:
    """Returns Blender 5.4 Outliner `sort_index` and `parented_sort_index` metadata for every member of `collection`."""
    return {member: CollectionOrder.of(entry) for member, entry in collection_entries(collection).items()}


def reordered(collection: bpy.types.Collection, order: Mapping[Member, CollectionOrder], /) -> Outcome[None]:
    """Writes `sort_index` (and `parented_sort_index` on `CollectionObject`) for each specified collection member."""
    entries = collection_entries(collection)

    def applied(rows: tuple[tuple[bpy.types.CollectionObject | bpy.types.CollectionChild, CollectionOrder], ...]) -> Outcome[None]:
        with ExitStack() as rollback:
            writes = (
                (entry, name, value, prior)
                for entry, target in rows
                for name, value, prior in (
                    ("sort_index", target.sort_index, entry.sort_index),
                    *(("parented_sort_index", index, entry.parented_sort_index) for index in target.parented_sort_index.to_list() if isinstance(entry, bpy.types.CollectionObject)),
                )
                if value != prior
            )

            def apply(entry: bpy.types.CollectionObject | bpy.types.CollectionChild, name: str, value: int, prior: int) -> Outcome[None]:
                return written(entry, (name,), value).map(lambda _: rollback.callback(setattr, entry, name, prior)).map(lambda _: None)

            return retained(reduce(lambda done, row: done.bind(lambda _: apply(*row)), writes, Ok(None)), rollback)

    return accumulated(
        option.of_optional(entries.get(member)).to_result_with(lambda: Fault.of(Reason.ABSENT, collection, member=member.name)).map(lambda entry: (entry, target)) for member, target in order.items()
    ).bind(applied)


def relinked(collection: bpy.types.Collection, members: tuple[Member, ...], *, linked: bool, scope: Option[ExitStack] = NOTHING) -> Outcome[tuple[Member, ...]]:
    """Changes native membership as a unit and optionally restores it when a caller's scope unwinds."""
    entries = collection_entries(collection)
    changed = tuple(item for item in dict.fromkeys(members) if (item in entries) is not linked)

    def edited(prior: tuple[Snapshot, ...]) -> Outcome[tuple[Member, ...]]:
        with ExitStack() as rollback:

            def step[T: Member](item: T, link: Callable[[T], None], unlink: Callable[[T], None], snapshot: Snapshot | None, /) -> Outcome[None]:
                def restore() -> None:
                    match snapshot:
                        case Snapshot():
                            link(item)
                            snapshot.apply(collection_entries(collection)[item])
                        case _:
                            unlink(item)

                action = link if linked else unlink
                return catch(action, exception=RuntimeError)(item).map_error(partial(Fault.of, HostReason.REFUSED, collection)).map(lambda _: rollback.callback(restore)).map(lambda _: None)

            def change(item: Member, snapshot: Snapshot | None, /) -> Outcome[None]:
                match item:
                    case bpy.types.Object():
                        return step(item, collection.objects.link, collection.objects.unlink, snapshot)
                    case bpy.types.Collection():
                        return step(item, collection.children.link, collection.children.unlink, snapshot)

            rows = zip(changed, (None for _ in changed) if linked else prior, strict=True)
            return retained(reduce(lambda done, row: done.bind(lambda _: change(*row)), rows, Ok(None)).map(lambda _: changed), rollback, scope)

    return (Ok(()) if linked else accumulated(Snapshot.capture(entries[item]) for item in changed)).bind(edited)


# --- [PLACEMENT]


def active_editable(view_layer: bpy.types.ViewLayer) -> Outcome[bpy.types.Collection]:
    """Returns active collection or nearest editable included ancestor."""
    active = view_layer.active_layer_collection
    path = next(((*ancestors, node) for node, ancestors in walked(view_layer.layer_collection) if node == active), ())
    return option.of_optional(next((layer.collection for layer in reversed(tuple(takewhile(lambda layer: not layer.exclude, path))) if editable(layer.collection)), None)).to_result_with(
        lambda: Fault.of(Reason.ABSENT, view_layer, member="active_layer_collection")
    )


def instanced(collection: bpy.types.Collection, target: bpy.types.Collection, name: str) -> Outcome[bpy.types.Object]:
    """Creates empty instancing collection in target under name, removing it on fault."""
    return kept_block(
        catch(bpy.data.objects.new, exception=RuntimeError)(name, None).map_error(partial(Fault.of, HostReason.REFUSED, name)),
        lambda made: (
            accumulated((written(made, ("instance_type",), "COLLECTION"), written(made, ("instance_collection",), collection)))
            .bind(lambda _: relinked(target, (made,), linked=True))
            .map(lambda _: made)
        ),
    )


def editable(collection: bpy.types.Collection) -> bool:
    return collection.is_editable and collection.override_library is None and collection.importer is None


# --- [LIFECYCLE]


def created(parent: Option[bpy.types.Collection], name: str) -> Outcome[bpy.types.Collection]:
    """Creates collection under parent named name, removing it on fault."""
    return kept_block(catch(bpy.data.collections.new, exception=RuntimeError)(name).map_error(partial(Fault.of, HostReason.REFUSED, name)), lambda made: parented(made, parent))


def cloned(collection: bpy.types.Collection, parent: Option[bpy.types.Collection]) -> Outcome[bpy.types.Collection]:
    """Returns shallow copy linked into parent, removing it on fault."""
    return kept_block(copied_block(collection), lambda made: parented(made, parent))


def duplicated(collection: bpy.types.Collection, parent: bpy.types.Collection, copies: frozenset[type[bpy.types.ID]]) -> Outcome[bpy.types.Collection]:
    """Duplicates local hierarchy with object data of `copies` types, preserving Outliner order and rolling back on fault."""
    return (
        option
        .of_optional(collection_entries(parent).get(collection))
        .to_result_with(lambda: Fault.of(Reason.ABSENT, parent, member=collection.name))
        .bind(Snapshot.capture)
        .bind(lambda entry: copy_hierarchy(collection, parent, copies, entry))
    )


def copy_hierarchy(collection: bpy.types.Collection, parent: bpy.types.Collection, copies: frozenset[type[bpy.types.ID]], placement: Snapshot) -> Outcome[bpy.types.Collection]:
    tree = tuple(reached((collection,), lambda held: (child for child in held.children if child.library is None)))
    with ExitStack() as rollback:

        def copied[T: bpy.types.ID](blocks: Iterable[T]) -> Outcome[dict[T, T]]:
            return accumulated(tracked(rollback, lambda copy: bpy.data.batch_remove(ids=(copy,)), copied_block(block)).map(lambda copy: (block, copy)) for block in blocks).map(dict[T, T])

        def finished(
            collections: dict[bpy.types.Collection, bpy.types.Collection], objects: dict[bpy.types.Object, bpy.types.Object], data: dict[bpy.types.ID, bpy.types.ID]
        ) -> Outcome[bpy.types.Collection]:
            def copied_parts(pair: tuple[bpy.types.ID, bpy.types.ID]) -> tuple[tuple[bpy.types.ID, bpy.types.ID], ...]:
                original, made = pair
                return tuple(
                    (source, target)
                    for prop in original.bl_rna.properties
                    if isinstance(prop, bpy.types.PointerProperty) and prop.is_readonly
                    for source, target in ((getattr(original, prop.identifier), getattr(made, prop.identifier)),)
                    if isinstance(source, bpy.types.ID) and isinstance(target, bpy.types.ID) and source != target
                )

            mapping = dict(reached(chain(collections.items(), objects.items(), data.items()), copied_parts))
            owned = frozenset(mapping.values())

            def custom(group: Struct | IDPropertyGroup) -> Outcome[None]:
                def remapped(value: object) -> Option[object]:
                    match value:
                        case bpy.types.ID() if value in mapping:
                            return Some(mapping[value])
                        case list() if any(isinstance(item, bpy.types.ID) and item in mapping for item in value):
                            return Some([mapping.get(item, item) if isinstance(item, bpy.types.ID) else item for item in value])
                        case _:
                            return NOTHING

                groups = reached((group,), lambda held: (item for value in held.values() for item in (value if isinstance(value, list) else (value,)) if isinstance(item, IDPropertyGroup)))
                changes = tuple((held, name, replacement) for held in groups for name, value in held.items() for replacement in remapped(value).to_list())
                return accumulated(
                    catch((held.id_properties_ensure() if isinstance(held, bpy.types.bpy_struct) else held).update, exception=ReferenceError)({name: replacement}).map_error(
                        partial(Fault.of, HostReason.REFUSED, f"{held!r}[{name!r}]")
                    )
                    for held, name, replacement in changes
                ).map(lambda _: None)

            @cache
            def references(owner: Struct, /) -> tuple[tuple[bpy.types.PointerProperty | bpy.types.CollectionProperty, object], ...]:
                return tuple((prop, getattr(owner, prop.identifier)) for prop in owner.bl_rna.properties if isinstance(prop, bpy.types.PointerProperty | bpy.types.CollectionProperty))

            def is_struct(value: object, /) -> TypeIs[Struct]:
                return isinstance(value, bpy.types.bpy_struct)

            def referenced(prop: bpy.types.PointerProperty | bpy.types.CollectionProperty, value: object, /) -> Iterable[Struct]:
                match prop, value:
                    case bpy.types.PointerProperty(is_readonly=True), bpy.types.ID() as block if block in owned:
                        return (block,)
                    case bpy.types.PointerProperty(), bpy.types.ID():
                        return ()
                    case bpy.types.PointerProperty(), child if is_struct(child) and child.id_data in owned:
                        return (child,)
                    case bpy.types.CollectionProperty(), Iterable() as items:
                        return (item for item in items if is_struct(item) and item.id_data in owned)
                    case _:
                        return ()

            def repaired(owner: Struct, /) -> Iterable[Outcome[None]]:
                yield from (
                    Descriptor(root=type(owner), prop=prop).write(owner, mapping[value]).map(lambda _: None)
                    for prop, value in references(owner)
                    if isinstance(prop, bpy.types.PointerProperty) and not prop.is_readonly and isinstance(value, bpy.types.ID) and value in mapping
                )
                yield from (custom(owner),) if hasattr(owner, "__getitem__") else ()

            def rebuilt(original: bpy.types.Collection) -> Outcome[None]:
                made = collections[original]
                members = (*original.objects, *original.children)
                wanted: tuple[Member, ...] = (*(objects[item] for item in original.objects), *(collections.get(child, child) for child in original.children))
                return (
                    accumulated(Snapshot.capture(held) for held in (*original.collection_objects, *original.collection_children))
                    .bind(
                        lambda values: (
                            relinked(made, members, linked=False)
                            .bind(lambda _: relinked(made, wanted, linked=True))
                            .map(lambda _: collection_entries(made))
                            .bind(lambda entries: accumulated(snapshot.apply(entries[item]).outcome for item, snapshot in zip(wanted, values)))
                        )
                    )
                    .map(lambda _: None)
                )

            def placed(_: tuple[None, ...]) -> Outcome[bpy.types.Collection]:
                made, rows = collections[collection], collection_entries(parent)
                ordered = (
                    *sorted((item for item, held in rows.items() if held.sort_index >= 0), key=lambda item: rows[item].sort_index),
                    *(item for item, held in rows.items() if held.sort_index < 0),
                )
                members = tuple(member for item in ordered for member in ((item, made) if item == collection else (item,)))

                def ordered_after(entries: dict[Member, bpy.types.CollectionObject | bpy.types.CollectionChild]) -> Outcome[bpy.types.Collection]:
                    updates = {item: CollectionOrder(sort_index=index) for index, item in enumerate(members) if entries[item].sort_index != index}
                    return placement.apply(entries[made]).outcome.bind(lambda _: reordered(parent, updates)).map(lambda _: made)

                return relinked(parent, (made,), linked=True).map(lambda _: collection_entries(parent)).bind(ordered_after)

            def positioned(pair: tuple[bpy.types.Object, bpy.types.Object]) -> None:
                original, made = pair
                made.matrix_parent_inverse = original.matrix_parent_inverse.copy()

            owners = reached(mapping.values(), lambda owner: chain.from_iterable(starmap(referenced, references(owner))))
            writes = chain.from_iterable(map(repaired, owners))
            return accumulated(writes).map(lambda _: seq.iter(positioned)(objects.items())).bind(lambda _: accumulated(map(rebuilt, tree))).bind(placed)

        return retained(
            copied(tree).bind(
                lambda collections: copied(dict.fromkeys(item for held in tree for item in held.objects)).bind(
                    lambda objects: copied(dict.fromkeys(block for item in objects for block in option.of_optional(item.data).to_list() if type(block) in copies)).bind(
                        lambda data: finished(collections, objects, data)
                    )
                )
            ),
            rollback,
        )


def grouped(item: bpy.types.Object, scene: bpy.types.Scene, name: str) -> Outcome[bpy.types.Collection]:
    """Adds object to a new collection under editable scene holders or scene root, removing the new collection on fault."""
    linking = frozenset(item.users_collection)
    holders = tuple(held for held in (scene.collection, *scene.collection.children_recursive) if held in linking and editable(held)) or (scene.collection,)
    return kept_block(
        created(NOTHING, name), lambda made: relinked(made, (item,), linked=True).bind(lambda _: accumulated(relinked(held, (made,), linked=True) for held in holders)).map(lambda _: made)
    )


def ungrouped(collection: bpy.types.Collection) -> Outcome[int]:
    """Dissolves collection into its parents, returning removed count."""
    members, users = (
        (*collection.objects, *collection.children),
        sorted(bpy.data.user_map(subset=(collection,), value_types={"COLLECTION", "SCENE"}).get(collection, ()), key=lambda held: held.name_full),
    )
    parents = (
        *(user for user in users if isinstance(user, bpy.types.Collection) and collection in user.children.values()),
        *(root for user in users if isinstance(user, bpy.types.Scene) and collection in (root := user.collection).children.values()),
    )
    with ExitStack() as rollback:
        joined = reduce(lambda done, parent: done.bind(lambda _: relinked(parent, members, linked=True, scope=Some(rollback)).map(lambda _: None)), parents, Ok(None))
        return retained(joined.bind(lambda _: released((collection,))), rollback)


def deleted(collection: bpy.types.Collection) -> Outcome[int]:
    """Removes a collection, its exclusively used local descendants, and the objects that lose their last user."""
    tree = frozenset((collection, *collection.children_recursive))
    users = bpy.data.user_map(subset=tuple(tree))
    shared = tuple(child for child in tree - {collection} if child.library is not None or child.use_fake_user or users.get(child, set()) - tree)
    included = tree - frozenset(reached(shared, lambda child: child.children))
    items = tuple(dict.fromkeys(item for owner in included for item in owner.objects))
    return released(tuple(included)).bind(lambda count: released(tuple(item for item in items if item.users == 0)).map(lambda orphans: count + orphans))


def parented(collection: bpy.types.Collection, parent: Option[bpy.types.Collection]) -> Outcome[bpy.types.Collection]:
    return parent.map(lambda held: relinked(held, (collection,), linked=True).map(lambda _: collection)).default_value(Ok(collection))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CollectionOrder", "active_editable", "cloned", "created", "deleted", "duplicated", "grouped", "instanced", "order_of", "relinked", "reordered", "ungrouped", "walked"]
