"""Collection membership, Blender 5.4 Outliner sort order (`sort_index` and `parented_sort_index`), placement, instancing, and lifetimes."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from functools import cache, partial, reduce
from itertools import chain, starmap, takewhile
from typing import Self, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import Block, seq
from expression.extra.result import catch
from idprop.types import IDPropertyGroup
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.trees import reached

from ..data.ids.ownership import copied_block, kept_block, released, retained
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

    def apply_entry(member: Member, target: CollectionOrder) -> Outcome[None]:
        match entries.get(member):
            case None:
                return Error(Fault.of(Reason.ABSENT, collection, member=member.name))
            case bpy.types.CollectionObject() as entry:
                writes = (written(entry, ("sort_index",), target.sort_index), *(written(entry, ("parented_sort_index",), index) for index in target.parented_sort_index.to_list()))
                return accumulated(writes).map(lambda _: None)
            case entry:
                return written(entry, ("sort_index",), target.sort_index).map(lambda _: None)

    return accumulated(starmap(apply_entry, order.items())).map(lambda _: None)


def relinked(collection: bpy.types.Collection, members: tuple[Member, ...], *, linked: bool) -> Outcome[tuple[Member, ...]]:
    """Links absent members, or unlinks present ones, once each through the host collection each belongs to."""
    held = frozenset((*collection.objects, *collection.children))
    changed = tuple(item for item in dict.fromkeys(members) if (item in held) is not linked)

    def step(item: Member) -> Outcome[None]:
        match item:
            case bpy.types.Object():
                action = collection.objects.link if linked else collection.objects.unlink
                return catch(action, exception=RuntimeError)(item).map_error(partial(Fault.of, HostReason.REFUSED, collection))
            case bpy.types.Collection():
                action_col = collection.children.link if linked else collection.children.unlink
                return catch(action_col, exception=RuntimeError)(item).map_error(partial(Fault.of, HostReason.REFUSED, collection))

    return accumulated(map(step, changed)).map(lambda _: changed)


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
    tree = tuple(reached((collection,), lambda held: (child for child in held.children if child.library is None)))
    with ExitStack() as rollback:

        def copied[T: bpy.types.ID](blocks: Iterable[T]) -> Outcome[dict[T, T]]:
            return accumulated(kept_block(copied_block(block), Ok, Some(rollback)).map(lambda held: (block, held)) for block in blocks).map(dict[T, T])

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
                return (
                    option
                    .of_optional(rows.get(collection))
                    .to_result_with(lambda: Fault.of(Reason.ABSENT, parent, member=collection.name))
                    .bind(Snapshot.capture)
                    .bind(
                        lambda values: relinked(parent, (made,), linked=True).map(lambda _: collection_entries(parent)).bind(lambda entries: values.apply(entries[made]).outcome.map(lambda _: entries))
                    )
                    .bind(
                        lambda entries: reduce(
                            lambda held, step: held.bind(step),
                            (
                                lambda _: written(entries[item], ("sort_index",), index).map(lambda _: None)
                                for index, item in tuple((index, item) for index, item in enumerate(members) if entries[item].sort_index != index)
                            ),
                            Ok(None),
                        )
                    )
                    .map(lambda _: made)
                )

            def positioned(pair: tuple[bpy.types.Object, bpy.types.Object]) -> None:
                original, made = pair
                made.matrix_parent_inverse = original.matrix_parent_inverse.copy()

            seq.iter(positioned)(objects.items())
            owners = reached(mapping.values(), lambda owner: chain.from_iterable(starmap(referenced, references(owner))))
            writes = chain.from_iterable(map(repaired, owners))
            return accumulated(writes).bind(lambda _: accumulated(rebuilt(held) for held in tree)).bind(placed)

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
    members, users = (*collection.objects, *collection.children), sorted(bpy.data.user_map(subset=(collection,), value_types={"COLLECTION", "SCENE"})[collection], key=lambda held: held.name_full)
    parents = (
        *(user for user in users if isinstance(user, bpy.types.Collection) and collection in user.children.values()),
        *(root for user in users if isinstance(user, bpy.types.Scene) and collection in (root := user.collection).children.values()),
    )
    return accumulated(relinked(parent, members, linked=True) for parent in parents).bind(lambda _: released((collection,)))


def deleted(collection: bpy.types.Collection) -> Outcome[int]:
    """Removes hierarchy and objects it orphans, returning removed count."""
    tree, items = tuple(dict.fromkeys((collection, *collection.children_recursive))), tuple(collection.all_objects)
    return released(tree).bind(lambda count: released(tuple(item for item in items if item.users == 0)).map(lambda orphans: count + orphans))


def parented(collection: bpy.types.Collection, parent: Option[bpy.types.Collection]) -> Outcome[bpy.types.Collection]:
    return parent.map(lambda held: relinked(held, (collection,), linked=True).map(lambda _: collection)).default_value(Ok(collection))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CollectionOrder", "active_editable", "cloned", "created", "deleted", "duplicated", "grouped", "instanced", "order_of", "relinked", "reordered", "ungrouped", "walked"]
