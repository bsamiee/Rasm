"""Collections: their members in Outliner order, the layer tree over them, and copies and removals of whole hierarchies."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from functools import cache, partial
from itertools import chain, starmap, takewhile

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import Block
from expression.extra.result import catch
from idprop.types import IDPropertyGroup

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.blocks import build_id, copy_id, remove_ids
from rasm.datablocks.objects.creation import create_object
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, is_collection, RnaOwner
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
from rasm.records.transactions import commit
from rasm.records.traversal import reachable

# --- [TYPES] ----------------------------------------------------------------------------

type CollectionMember = bpy.types.Object | bpy.types.Collection

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [MEMBERS]


def collection_entries(collection: bpy.types.Collection, /) -> dict[CollectionMember, bpy.types.CollectionObject | bpy.types.CollectionChild]:
    """Returns the entry of each member, children before objects, which holds its Outliner order (`sort_index`, `parented_sort_index`) and light linking."""
    return dict[CollectionMember, bpy.types.CollectionObject | bpy.types.CollectionChild](
        chain(zip(collection.children, collection.collection_children), zip(collection.objects, collection.collection_objects))
    )


def change_members(
    collection: bpy.types.Collection, /, *, link: Iterable[CollectionMember] = (), unlink: Iterable[CollectionMember] = (), scope: ExitStack | None = None
) -> Outcome[tuple[CollectionMember, ...]]:
    """Unlinks and links members together, a member named in both staying. A fault or the scope puts them back with their place in the Outliner.

    Returns:
        The members it changed, without those already as asked.
    """
    entries, wanted = collection_entries(collection), dict.fromkeys(link)
    leaving = tuple(item for item in dict.fromkeys(unlink) if item in entries and item not in wanted)
    joining = tuple(item for item in wanted if item not in entries)

    def restore(item: CollectionMember, entry: Snapshot, /) -> None:
        _link(collection, item)
        entry.apply(collection_entries(collection)[item])

    def changed(places: tuple[Snapshot, ...]) -> Outcome[tuple[CollectionMember, ...]]:
        with ExitStack() as rollback:

            def leave(item: CollectionMember, entry: Snapshot, /) -> Outcome[None]:
                return bpy_call(collection, _unlink, collection, item).map(lambda _: rollback.callback(restore, item, entry)).map(lambda _: None)

            def join(item: CollectionMember, /) -> Outcome[None]:
                return bpy_call(collection, _link, collection, item).map(lambda _: rollback.callback(_unlink, collection, item)).map(lambda _: None)

            steps = chain(starmap(leave, zip(leaving, places, strict=True)), map(join, joining))
            return commit(completed(steps).map(lambda _: (*leaving, *joining)), rollback, scope)

    return accumulated(Snapshot.capture(entries[item]) for item in leaving).bind(changed)


def _link(collection: bpy.types.Collection, item: CollectionMember, /) -> None:
    match item:
        case bpy.types.Object():
            collection.objects.link(item)
        case bpy.types.Collection():
            collection.children.link(item)


def _unlink(collection: bpy.types.Collection, item: CollectionMember, /) -> None:
    match item:
        case bpy.types.Object():
            collection.objects.unlink(item)
        case bpy.types.Collection():
            collection.children.unlink(item)


def order_members(
    collection: bpy.types.Collection, order: Mapping[CollectionMember, int], /, *, parented: Mapping[bpy.types.Object, int] | None = None, scope: ExitStack | None = None
) -> Outcome[None]:
    """Writes the Outliner's order of members, and with `parented` that of objects below their parent. Members left out keep their index."""
    entries = collection_entries(collection)
    rows = (*((member, "sort_index", index) for member, index in order.items()), *((member, "parented_sort_index", index) for member, index in (parented or {}).items()))

    def ordered(writes: tuple[tuple[BpyStruct, str, int], ...]) -> Outcome[None]:
        with ExitStack() as rollback:
            return commit(completed(write(entry, {name: index}, scope=rollback) for entry, name, index in writes).map(lambda _: None), rollback, scope)

    return accumulated(
        option.of_optional(entries.get(member)).to_result_with(lambda: Fault.of(Reason.ABSENT, collection, member=member.name)).map(lambda entry: (entry, name, index)) for member, name, index in rows
    ).bind(ordered)


# --- [LAYERS]


def layer_collections(root: bpy.types.LayerCollection, /) -> Block[tuple[bpy.types.LayerCollection, tuple[bpy.types.LayerCollection, ...]]]:
    """Returns a layer collection and all below it, parents first, each with its ancestors from the root down."""

    def children(path: tuple[bpy.types.LayerCollection, tuple[bpy.types.LayerCollection, ...]]) -> tuple[tuple[bpy.types.LayerCollection, tuple[bpy.types.LayerCollection, ...]], ...]:
        node, ancestors = path
        return tuple((child, (*ancestors, node)) for child in node.children)

    return reachable(((root, ()),), children)


def active_collection(view_layer: bpy.types.ViewLayer, /) -> Outcome[bpy.types.Collection]:
    """Returns the collection new objects can go into: the active one, or its nearest ancestor that is editable and not excluded."""
    active = view_layer.active_layer_collection
    path = next(((*ancestors, node) for node, ancestors in layer_collections(view_layer.layer_collection) if node == active), ())
    included = tuple(takewhile(lambda layer: not layer.exclude, path))
    return option.of_optional(next((layer.collection for layer in reversed(included) if _editable(layer.collection)), None)).to_result_with(
        lambda: Fault.of(Reason.ABSENT, view_layer, member="active_layer_collection")
    )


def _editable(collection: bpy.types.Collection, /) -> bool:
    return collection.is_editable and collection.override_library is None and collection.importer is None


# --- [CREATION]


def create_collection(name: str, /, *, parent: bpy.types.Collection | None = None) -> Outcome[bpy.types.Collection]:
    """Makes a collection below a parent, or one nothing holds without it."""
    return build_id(catch(bpy.data.collections.new, exception=RuntimeError)(name).map_error(partial(Fault.of, BlenderReason.REFUSED, name)), partial(_placed, parent))


def copy_collection(collection: bpy.types.Collection, /, *, parent: bpy.types.Collection | None = None) -> Outcome[bpy.types.Collection]:
    """Makes a second collection of the same members below a parent, or one nothing holds without it."""
    return build_id(copy_id(collection), partial(_placed, parent))


def _placed(parent: bpy.types.Collection | None, collection: bpy.types.Collection, /) -> Outcome[bpy.types.Collection]:
    return Ok(collection) if parent is None else change_members(parent, link=(collection,)).map(lambda _: collection)


def instance_collection(collection: bpy.types.Collection, target: bpy.types.Collection, name: str, /) -> Outcome[bpy.types.Object]:
    """Makes an empty in the target collection that instances another collection."""
    return create_object(name, None, target, configure=lambda item: write(item, {"instance_type": "COLLECTION", "instance_collection": collection}))


def group_objects(items: tuple[bpy.types.Object, ...], scene: bpy.types.Scene, name: str, /) -> Outcome[bpy.types.Collection]:
    """Links objects into a new collection, placed below each editable collection of the scene that holds one of them, or below the scene's own."""
    linking = frozenset(chain.from_iterable(item.users_collection for item in items))
    holders = tuple(held for held in (scene.collection, *scene.collection.children_recursive) if held in linking and _editable(held)) or (scene.collection,)
    return build_id(create_collection(name), lambda made: change_members(made, link=items).bind(lambda _: accumulated(change_members(held, link=(made,)) for held in holders)).map(lambda _: made))


# --- [HIERARCHIES]


def duplicate_collection(collection: bpy.types.Collection, parent: bpy.types.Collection, /, *, copies: frozenset[type[bpy.types.ID]] = frozenset()) -> Outcome[bpy.types.Collection]:
    """Copies a collection below a parent with every local collection and object in it, placed after the first one, and object data of the types in `copies`.

    Pointers and custom properties between the copied data-blocks name the copies.

    Returns:
        The copy, a fault removing every data-block it made.
    """
    return (
        option
        .of_optional(collection_entries(parent).get(collection))
        .to_result_with(lambda: Fault.of(Reason.ABSENT, parent, member=collection.name))
        .bind(Snapshot.capture)
        .bind(lambda entry: _copied_hierarchy(collection, parent, copies, entry))
    )


def _copied_hierarchy(collection: bpy.types.Collection, parent: bpy.types.Collection, copies: frozenset[type[bpy.types.ID]], place: Snapshot, /) -> Outcome[bpy.types.Collection]:
    tree = reachable((collection,), lambda held: (child for child in held.children if child.library is None))
    sources = dict.fromkeys(item for held in tree for item in held.objects)
    blocks = dict.fromkeys(block for item in sources if (block := item.data) is not None and type(block) in copies)

    with ExitStack() as rollback:
        pending = list[bpy.types.ID]()
        rollback.callback(lambda: remove_ids(tuple(pending)))

        def copied[T: bpy.types.ID](originals: Iterable[T]) -> Outcome[dict[T, T]]:
            def recorded(original: T, made: T) -> tuple[T, T]:
                pending.append(made)
                return original, made

            return accumulated(copy_id(block).map(partial(recorded, block)) for block in originals).map(dict[T, T])

        def finished(
            collections: dict[bpy.types.Collection, bpy.types.Collection], objects: dict[bpy.types.Object, bpy.types.Object], data: dict[bpy.types.ID, bpy.types.ID]
        ) -> Outcome[bpy.types.Collection]:
            def rebuilt(original: bpy.types.Collection) -> Outcome[None]:
                made, entries = collections[original], collection_entries(original)
                swaps = {member: target for member in entries if (target := objects[member] if isinstance(member, bpy.types.Object) else collections.get(member, member)) != member}

                def restored(places: tuple[Snapshot, ...]) -> Outcome[None]:
                    held = collection_entries(made)
                    return completed(entry.apply(held[target]).outcome for target, entry in zip(swaps.values(), places, strict=True)).map(lambda _: None)

                return accumulated(Snapshot.capture(entries[member]) for member in swaps).bind(lambda places: change_members(made, link=swaps.values(), unlink=swaps).bind(lambda _: restored(places)))

            def parented(_: None) -> None:
                for original, made in objects.items():
                    made.matrix_parent_inverse = original.matrix_parent_inverse.copy()

            return (
                _repointed({**collections, **objects, **data})
                .map(parented)
                .bind(lambda _: accumulated(map(rebuilt, tree)))
                .bind(lambda _: _placed_after(collection, collections[collection], parent, place))
            )

        return commit(combined(copied(tree), copied(sources), copied(blocks)).bind(finished), rollback)


def _placed_after(collection: bpy.types.Collection, made: bpy.types.Collection, parent: bpy.types.Collection, place: Snapshot, /) -> Outcome[bpy.types.Collection]:
    """Links a copy into the parent behind the collection it copies, with the state that one's entry held."""
    rows = collection_entries(parent)
    ordered = sorted(rows, key=lambda item: ((index := rows[item].sort_index) < 0, max(index, -1)))
    at = ordered.index(collection) + 1

    def behind(entries: dict[CollectionMember, bpy.types.CollectionObject | bpy.types.CollectionChild]) -> Outcome[bpy.types.Collection]:
        updates = {item: index for index, item in enumerate((*ordered[:at], made, *ordered[at:])) if entries[item].sort_index != index}
        return place.apply(entries[made]).outcome.bind(lambda _: order_members(parent, updates)).map(lambda _: made)

    return change_members(parent, link=(made,)).map(lambda _: collection_entries(parent)).bind(behind)


def _repointed(copies: Mapping[bpy.types.ID, bpy.types.ID], /) -> Outcome[None]:
    """Turns every pointer and custom property of the copies, their embedded data-blocks included, from a copied data-block to its copy."""

    def embedded(pair: tuple[bpy.types.ID, bpy.types.ID]) -> tuple[tuple[bpy.types.ID, bpy.types.ID], ...]:
        original, made = pair
        return tuple(
            (source, target)
            for prop in original.bl_rna.properties
            if isinstance(prop, bpy.types.PointerProperty) and prop.is_readonly
            for source, target in ((getattr(original, prop.identifier), getattr(made, prop.identifier)),)
            if isinstance(source, bpy.types.ID) and isinstance(target, bpy.types.ID) and source != target
        )

    mapping = dict(reachable(copies.items(), embedded))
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

    def held_structs(owner: BpyStruct, /) -> Iterable[BpyStruct]:
        return (
            child for _, value in references(owner) for child in (value if is_collection(value) else (value,)) if child is not None and not isinstance(child, bpy.types.ID) and child.id_data in owned
        )

    def repointed(owner: BpyStruct, /) -> Iterable[Outcome[None]]:
        yield from (
            Descriptor(root=type(owner), prop=prop).write(owner, mapping[value]).map(lambda _: None)
            for prop, value in references(owner)
            if isinstance(prop, bpy.types.PointerProperty) and not prop.is_readonly and isinstance(value, bpy.types.ID) and value in mapping
        )
        yield from (custom(owner),) if hasattr(owner, "__getitem__") else ()

    return accumulated(chain.from_iterable(map(repointed, reachable(mapping.values(), held_structs)))).map(lambda _: None)


def ungroup_collection(collection: bpy.types.Collection, /) -> Outcome[int]:
    """Removes a collection alone, its members going to every collection that held it."""
    members, users = (
        (*collection.objects, *collection.children),
        sorted(bpy.data.user_map(subset=(collection,), value_types={"COLLECTION", "SCENE"}).get(collection, ()), key=lambda held: held.name_full),
    )
    parents = (
        *(user for user in users if isinstance(user, bpy.types.Collection) and collection in user.children.values()),
        *(root for user in users if isinstance(user, bpy.types.Scene) and collection in (root := user.collection).children.values()),
    )
    with ExitStack() as rollback:
        return commit(completed(change_members(parent, link=members, scope=rollback) for parent in parents).bind(lambda _: remove_ids((collection,))), rollback)


def remove_collection(collection: bpy.types.Collection, /) -> Outcome[int]:
    """Removes a collection, the local collections only it holds, and the objects no other collection holds, and returns how many went."""
    tree = frozenset((collection, *collection.children_recursive))
    users = bpy.data.user_map(subset=tuple(tree))
    shared = tuple(child for child in tree - {collection} if child.library is not None or child.use_fake_user or users.get(child, set()) - tree)
    included = tree - frozenset(reachable(shared, lambda child: child.children))
    items = tuple(dict.fromkeys(item for owner in included for item in owner.objects))
    return remove_ids(tuple(included)).bind(lambda count: remove_ids(tuple(item for item in items if item.users == 0)).map(lambda orphans: count + orphans))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "active_collection",
    "change_members",
    "collection_entries",
    "copy_collection",
    "create_collection",
    "duplicate_collection",
    "group_objects",
    "instance_collection",
    "layer_collections",
    "order_members",
    "remove_collection",
    "ungroup_collection",
]
