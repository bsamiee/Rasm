"""Collection membership, Outliner order, placement and instancing."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import cache, partial
from itertools import chain, repeat, takewhile

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import Block, seq
from expression.extra.result import catch
from idprop.types import IDPropertyGroup

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.blocks import build_id, copy_id, remove_ids
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, is_collection, RnaOwner
from rasm.datablocks.rna.writes import assigned, edited
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
from rasm.records.transactions import commit
from rasm.records.traversal import reachable
from rasm.scene_editing.objects.creation import spawned

# --- [TYPES] ----------------------------------------------------------------------------

type CollectionMember = bpy.types.Object | bpy.types.Collection

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [MEMBERSHIP]


def collection_entries(collection: bpy.types.Collection) -> dict[CollectionMember, bpy.types.CollectionObject | bpy.types.CollectionChild]:
    """Returns the entry of each member by member, children before objects."""
    return dict[CollectionMember, bpy.types.CollectionObject | bpy.types.CollectionChild](
        chain(zip(collection.children, collection.collection_children), zip(collection.objects, collection.collection_objects))
    )


def membership(collection: bpy.types.Collection, item: CollectionMember, /) -> tuple[Callable[[], None], Callable[[], None]]:
    match item:
        case bpy.types.Object():
            return partial(collection.objects.link, item), partial(collection.objects.unlink, item)
        case bpy.types.Collection():
            return partial(collection.children.link, item), partial(collection.children.unlink, item)


def order_of(collection: bpy.types.Collection, /, *, parented: bool = False) -> dict[CollectionMember, int]:
    """Reads native Outliner indices, or the parented indices of object entries."""
    rows = collection_entries(collection).items()
    return {member: entry.parented_sort_index for member, entry in rows if isinstance(entry, bpy.types.CollectionObject)} if parented else {member: entry.sort_index for member, entry in rows}


def reordered(collection: bpy.types.Collection, order: Mapping[CollectionMember, int], /, *, parented: Mapping[bpy.types.Object, int] | None = None) -> Outcome[None]:
    """Writes native Outliner indices and optionally object indices within parents."""
    entries = collection_entries(collection)
    writes = (*((member, "sort_index", index) for member, index in order.items()), *((member, "parented_sort_index", index) for member, index in (parented or {}).items()))

    def apply(rows: tuple[tuple[bpy.types.CollectionObject | bpy.types.CollectionChild, str, int], ...]) -> Outcome[None]:
        with ExitStack() as rollback:
            return commit(completed(edited(rollback, entry, {name: index}) for entry, name, index in rows).map(lambda _: None), rollback)

    return accumulated(
        option.of_optional(entries.get(member)).to_result_with(lambda: Fault.of(Reason.ABSENT, collection, member=member.name)).map(lambda entry: (entry, name, index))
        for member, name, index in writes
    ).bind(apply)


def relinked(collection: bpy.types.Collection, members: tuple[CollectionMember, ...], *, linked: bool, scope: Option[ExitStack] = NOTHING) -> Outcome[tuple[CollectionMember, ...]]:
    """Changes native membership as a unit and optionally restores it when a caller's scope unwinds."""
    entries = collection_entries(collection)
    changed = tuple(item for item in dict.fromkeys(members) if (item in entries) is not linked)

    def restored(item: CollectionMember, link: Callable[[], None], snapshot: Snapshot, /) -> None:
        link()
        snapshot.apply(collection_entries(collection)[item])

    def applied(prior: Iterable[Snapshot | None]) -> Outcome[tuple[CollectionMember, ...]]:
        with ExitStack() as rollback:

            def change(item: CollectionMember, snapshot: Snapshot | None) -> Outcome[None]:
                link, unlink = membership(collection, item)
                action, undo = (link, unlink) if snapshot is None else (unlink, partial(restored, item, link, snapshot))
                return bpy_call(collection, action).map(lambda _: rollback.callback(undo)).map(lambda _: None)

            return commit(completed(map(change, changed, prior)).map(lambda _: changed), rollback, scope)

    return applied(repeat(None)) if linked else accumulated(Snapshot.capture(entries[item]) for item in changed).bind(applied)


# --- [PLACEMENT]


def walked(root: bpy.types.LayerCollection) -> Block[tuple[bpy.types.LayerCollection, tuple[bpy.types.LayerCollection, ...]]]:
    """Returns layer tree in preorder, each node with ancestors root first."""

    def children(path: tuple[bpy.types.LayerCollection, tuple[bpy.types.LayerCollection, ...]]) -> tuple[tuple[bpy.types.LayerCollection, tuple[bpy.types.LayerCollection, ...]], ...]:
        node, ancestors = path
        return tuple((child, (*ancestors, node)) for child in node.children)

    return reachable(((root, ()),), children)


def active_editable(view_layer: bpy.types.ViewLayer) -> Outcome[bpy.types.Collection]:
    """Returns active collection or nearest editable included ancestor."""
    active = view_layer.active_layer_collection
    path = next(((*ancestors, node) for node, ancestors in walked(view_layer.layer_collection) if node == active), ())
    return option.of_optional(next((layer.collection for layer in reversed(tuple(takewhile(lambda layer: not layer.exclude, path))) if editable(layer.collection)), None)).to_result_with(
        lambda: Fault.of(Reason.ABSENT, view_layer, member="active_layer_collection")
    )


def instanced(collection: bpy.types.Collection, target: bpy.types.Collection, name: str) -> Outcome[bpy.types.Object]:
    """Creates empty instancing collection in target under name, removing it on fault."""
    return spawned(name, None, target, configure=lambda item: assigned(item, {("instance_type",): "COLLECTION", ("instance_collection",): collection}))


def editable(collection: bpy.types.Collection) -> bool:
    return collection.is_editable and collection.override_library is None and collection.importer is None


# --- [LIFECYCLE]


def created(parent: Option[bpy.types.Collection], name: str) -> Outcome[bpy.types.Collection]:
    """Creates collection under parent named name, removing it on fault."""
    return build_id(catch(bpy.data.collections.new, exception=RuntimeError)(name).map_error(partial(Fault.of, BlenderReason.REFUSED, name)), lambda made: parented(made, parent))


def cloned(collection: bpy.types.Collection, parent: Option[bpy.types.Collection]) -> Outcome[bpy.types.Collection]:
    """Returns shallow copy linked into parent, removing it on fault."""
    return build_id(copy_id(collection), lambda made: parented(made, parent))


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
    tree = reachable((collection,), lambda held: (child for child in held.children if child.library is None))
    sources = dict.fromkeys(item for held in tree for item in held.objects)
    blocks = dict.fromkeys(block for item in sources if (block := item.data) is not None and type(block) in copies)
    with ExitStack() as rollback:
        pending = list[bpy.types.ID]()
        rollback.callback(bpy.data.batch_remove, ids=pending)

        def recorded[T: bpy.types.ID](source: T, copy: T) -> tuple[T, T]:
            pending.append(copy)
            return source, copy

        def copied[T: bpy.types.ID](blocks: Iterable[T]) -> Outcome[dict[T, T]]:
            return accumulated(copy_id(block).map(partial(recorded, block)) for block in blocks).map(dict[T, T])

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

            mapping = dict(reachable(chain(collections.items(), objects.items(), data.items()), copied_parts))
            owned = frozenset(mapping.values())

            def remapped(value: object) -> Option[object]:
                match value:
                    case bpy.types.ID() if value in mapping:
                        return Some(mapping[value])
                    case list() if (replacements := [mapping.get(item, item) if isinstance(item, bpy.types.ID) else item for item in value]) != value:
                        return Some(replacements)
                    case _:
                        return NOTHING

            def custom(group: BpyStruct | IDPropertyGroup) -> Outcome[None]:
                groups = reachable((group,), lambda held: (item for value in held.values() for item in (value if isinstance(value, list) else (value,)) if isinstance(item, IDPropertyGroup)))
                return accumulated(
                    bpy_call(held, (held.id_properties_ensure() if isinstance(held, bpy.types.bpy_struct) else held).update, changes)
                    for held in groups
                    if (changes := {name: replacement for name, value in held.items() for replacement in remapped(value).to_list()})
                ).map(lambda _: None)

            @cache
            def references(owner: BpyStruct, /) -> tuple[tuple[bpy.types.PointerProperty | bpy.types.CollectionProperty, RnaOwner | None], ...]:
                return tuple((prop, getattr(owner, prop.identifier)) for prop in owner.bl_rna.properties if isinstance(prop, bpy.types.PointerProperty | bpy.types.CollectionProperty))

            def children(owner: BpyStruct, /) -> Iterable[BpyStruct]:
                return (
                    child
                    for _, value in references(owner)
                    for child in (value if is_collection(value) else (value,))
                    if child is not None and not isinstance(child, bpy.types.ID) and child.id_data in owned
                )

            def repaired(owner: BpyStruct, /) -> Iterable[Outcome[None]]:
                yield from (
                    Descriptor(root=type(owner), prop=prop).write(owner, mapping[value]).map(lambda _: None)
                    for prop, value in references(owner)
                    if isinstance(prop, bpy.types.PointerProperty) and not prop.is_readonly and isinstance(value, bpy.types.ID) and value in mapping
                )
                yield from (custom(owner),) if hasattr(owner, "__getitem__") else ()

            def rebuilt(original: bpy.types.Collection) -> Outcome[None]:
                made = collections[original]
                edits = tuple(
                    (target, entry, membership(made, member)[1], membership(made, target)[0])
                    for member, entry in collection_entries(original).items()
                    if (target := objects[member] if isinstance(member, bpy.types.Object) else collections.get(member, member)) != member
                )
                operations = chain((unlink for _, _, unlink, _ in edits), (link for _, _, _, link in edits))

                def restored(values: tuple[Snapshot, ...]) -> Outcome[None]:
                    entries = collection_entries(made)
                    return completed(snapshot.apply(entries[target]).outcome for (target, *_), snapshot in zip(edits, values, strict=True)).map(lambda _: None)

                return accumulated(Snapshot.capture(entry) for _, entry, _, _ in edits).bind(
                    lambda values: completed(bpy_call(made, operation) for operation in operations).bind(lambda _: restored(values))
                )

            def placed(_: tuple[None, ...]) -> Outcome[bpy.types.Collection]:
                made, rows = collections[collection], collection_entries(parent)
                ordered = sorted(rows, key=lambda item: ((index := rows[item].sort_index) < 0, max(index, -1)))
                at = ordered.index(collection) + 1
                members = (*ordered[:at], made, *ordered[at:])

                def ordered_after(entries: dict[CollectionMember, bpy.types.CollectionObject | bpy.types.CollectionChild]) -> Outcome[bpy.types.Collection]:
                    updates = {item: index for index, item in enumerate(members) if entries[item].sort_index != index}
                    return placement.apply(entries[made]).outcome.bind(lambda _: reordered(parent, updates)).map(lambda _: made)

                return relinked(parent, (made,), linked=True).map(lambda _: collection_entries(parent)).bind(ordered_after)

            def positioned(pair: tuple[bpy.types.Object, bpy.types.Object]) -> None:
                original, made = pair
                made.matrix_parent_inverse = original.matrix_parent_inverse.copy()

            owners = reachable(mapping.values(), children)
            writes = chain.from_iterable(map(repaired, owners))
            return accumulated(writes).map(lambda _: seq.iter(positioned)(objects.items())).bind(lambda _: accumulated(map(rebuilt, tree))).bind(placed)

        return commit(combined(copied(tree), copied(sources), copied(blocks)).bind(finished), rollback)


def grouped(item: bpy.types.Object, scene: bpy.types.Scene, name: str) -> Outcome[bpy.types.Collection]:
    """Adds object to a new collection under editable scene holders or scene root, removing the new collection on fault."""
    linking = frozenset(item.users_collection)
    holders = tuple(held for held in (scene.collection, *scene.collection.children_recursive) if held in linking and editable(held)) or (scene.collection,)
    return build_id(created(NOTHING, name), lambda made: relinked(made, (item,), linked=True).bind(lambda _: accumulated(relinked(held, (made,), linked=True) for held in holders)).map(lambda _: made))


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
        return commit(completed(relinked(parent, members, linked=True, scope=Some(rollback)) for parent in parents).bind(lambda _: remove_ids((collection,))), rollback)


def deleted(collection: bpy.types.Collection) -> Outcome[int]:
    """Removes a collection, its exclusively used local descendants, and the objects that lose their last user."""
    tree = frozenset((collection, *collection.children_recursive))
    users = bpy.data.user_map(subset=tuple(tree))
    shared = tuple(child for child in tree - {collection} if child.library is not None or child.use_fake_user or users.get(child, set()) - tree)
    included = tree - frozenset(reachable(shared, lambda child: child.children))
    items = tuple(dict.fromkeys(item for owner in included for item in owner.objects))
    return remove_ids(tuple(included)).bind(lambda count: remove_ids(tuple(item for item in items if item.users == 0)).map(lambda orphans: count + orphans))


def parented(collection: bpy.types.Collection, parent: Option[bpy.types.Collection]) -> Outcome[bpy.types.Collection]:
    return parent.map(lambda held: relinked(held, (collection,), linked=True).map(lambda _: collection)).default_value(Ok(collection))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "CollectionMember",
    "active_editable",
    "cloned",
    "collection_entries",
    "created",
    "deleted",
    "duplicated",
    "grouped",
    "instanced",
    "order_of",
    "relinked",
    "reordered",
    "ungrouped",
    "walked",
]
