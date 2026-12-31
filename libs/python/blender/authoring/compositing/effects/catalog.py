"""The effects a scene can take and their order, and the ones it has: placed, changed, moved, duplicated and removed."""

from abc import abstractmethod
from collections.abc import Callable, Generator, Iterable, Mapping, Sequence
from contextlib import contextmanager, ExitStack
from functools import cached_property, partial, reduce
from itertools import starmap
from operator import or_
from types import MappingProxyType
from typing import final, overload, override, TypeGuard

import bpy
from expression import Error, Ok, option
import msgspec
from typing_extensions import TypeForm

from rasm.compositing.color.working_space import group_users
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Entry, FromFile, Mix, numbered, Start
from rasm.compositing.effects.entries import Pinned, place_group, PlacedEffect, tagged, Toward
from rasm.compositing.effects.scene_settings import hold_settings
from rasm.compositing.operations.blending import Blend
from rasm.datablocks.animation import clear_animation, copy_animation
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import storable
from rasm.nodes.interfaces.controls import controls, item_key, replace_controls
from rasm.nodes.trees.keys import GroupUser
from rasm.nodes.trees.links import nested
from rasm.records.faults import accumulated, completed, Fault, keyed, Outcome, present, Reason
from rasm.records.fields import Identifier, Name
from rasm.records.names import words
from rasm.records.transactions import commit, remove_on_exit, unwrap
from rasm.render.compositor_effects import add_effect, Enabled, move_effect, remove_effect

# --- [TYPES] ----------------------------------------------------------------------------


@final
class Phase(msgspec.Struct, frozen=True, kw_only=True):
    """Run of effects in processing order, each member one rank. A rank of several effects takes one of them at a time."""

    key: Identifier
    members: tuple[CompositorEffect | tuple[CompositorEffect, ...], ...]


@final
class Offer(msgspec.Struct, frozen=True, kw_only=True):
    """Row of an Add menu: an effect at its first values, or at settings it can begin with, which have a name of their own."""

    effect: CompositorEffect
    phase: Phase
    rank: int
    exclusive: bool
    start: Start | None = None

    @property
    def key(self) -> Identifier:
        """Command key for the effect or named starting values."""
        return self.effect.kind if self.start is None else item_key(self.effect.kind, *map(str.lower, words(self.start.name)))

    @property
    def title(self) -> str:
        """Name shown in the menu."""
        return self.effect.title if self.start is None else self.start.name

    @property
    def synonyms(self) -> tuple[str, ...]:
        """Other words a search finds this row by."""
        return (self.start or self.effect).synonyms

    @property
    def item(self) -> tuple[Identifier, str, str | None]:
        """Row of an enum property."""
        return self.key, self.title, self.effect.description

    def entry(self, scene: bpy.types.Scene, /) -> Outcome[Entry]:
        """Returns what the row adds to a scene, with seeds no effect there has."""
        return self.effect.seeded(scene, self.start).bind(lambda held: numbered(held, scene)).map(Entry)


@final
class EffectCatalog(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Effects on offer in processing order, with the groups that keep an end of the stack.

    The closing rank forms the picture for a display. Phases before it work on scene-linear light, and no edit moves their effects behind it.
    Effects that rank behind it read display color, so a scene that runs one of them takes `closing` unless a rival already forms the picture.
    """

    phases: tuple[Phase, ...]
    closing: CompositorEffect | None = None
    pinned: tuple[Pinned, ...] = ()

    @cached_property
    def keyed(self) -> Mapping[Identifier, Offer]:
        """Each effect at its place in the catalog. A tuple reserves its rank even for a single effect."""
        members = ((phase, member) for phase in self.phases for member in phase.members)
        return MappingProxyType({
            effect.kind: Offer(effect=effect, phase=phase, rank=rank, exclusive=isinstance(member, tuple))
            for rank, (phase, member) in enumerate(members)
            for effect in (member if isinstance(member, tuple) else (member,))
        })

    @cached_property
    def effects(self) -> tuple[CompositorEffect, ...]:
        """Every effect in processing order."""
        return tuple(row.effect for row in self.keyed.values())

    # --- [FORMATION]

    @cached_property
    def closing_rank(self) -> int | None:
        """Rank that forms the picture for a display."""
        return None if self.closing is None else self.keyed[self.closing.kind].rank

    def closes(self, effect: CompositorEffect | None, /) -> bool:
        """Whether this effect occupies the rank that forms the picture for a display."""
        return self.closing_rank is not None and effect is not None and self.keyed[effect.kind].rank == self.closing_rank

    def forms(self, entries: Iterable[Entry], /) -> bool:
        """Whether one of these forms the picture for a display."""
        return any(row.rank == self.closing_rank for entry in entries if (row := self.keyed.get(entry.kind)) is not None)

    def reads_display(self, kind: Identifier, /) -> bool:
        """Whether an effect works on the picture after image formation."""
        return self.closing_rank is not None and kind in self.keyed and self.keyed[kind].rank > self.closing_rank

    def unformed(self, kinds: Iterable[Identifier], /) -> bool:
        """Whether effects of these kinds read display color with none among them that forms the picture."""
        closing = self.closing_rank
        ranks = {self.keyed[kind].rank for kind in kinds if kind in self.keyed}
        return closing is not None and closing not in ranks and any(rank > closing for rank in ranks)

    # --- [LOOKUP]

    @cached_property
    def form(self) -> TypeForm[CompositorRecord]:
        """Union of the record types, for a decoder."""
        return reduce(or_, (effect.record for effect in self.effects))

    @overload
    def find[R: CompositorRecord](self, kind: type[R] | Entry[R], /) -> Outcome[CompositorEffect[R]]: ...
    @overload
    def find(self, kind: Identifier, /) -> Outcome[CompositorEffect]: ...
    def find[R: CompositorRecord](self, kind: Identifier | type[R] | Entry[R], /) -> Outcome[CompositorEffect] | Outcome[CompositorEffect[R]]:
        """Returns the effect of an entry, a record class or its key."""
        if isinstance(kind, str):
            return present(tuple(self.keyed), kind, self.keyed.get(kind)).map(lambda row: row.effect)
        record = type(kind.record) if isinstance(kind, Entry) else kind
        held = self.keyed.get(key := item_key(record))
        return Ok(held.effect) if held is not None and _offers(held.effect, record) else Error(Fault.of(Reason.ABSENT, tuple(self.keyed), member=key))

    @cached_property
    def strip_effects(self) -> Mapping[Identifier, CompositorEffect]:
        """Effects by ownership key of the strip or strip modifier that runs them."""
        return MappingProxyType({strip_key(effect.kind, whole=whole): effect for effect in self.effects for whole in (False, True)})

    def running(self, owner: GroupUser, namespace: str, /) -> CompositorEffect | None:
        """Returns the effect whose group a scene effect, strip or modifier runs, nothing for any other group."""
        tag = option.of_optional(owner.node_group).bind(partial(OwnershipTag.read, namespace)).to_optional()
        if tag is None:
            return None
        if isinstance(owner, bpy.types.CompositorStrip | bpy.types.SequencerCompositorModifierData) and tag.key in self.strip_effects:
            return self.strip_effects[tag.key]
        return row.effect if (row := self.keyed.get(tag.key)) is not None else self.strip_effects.get(tag.key)

    @cached_property
    def offers(self) -> Mapping[Identifier, Offer]:
        """Everything a menu can add by its key, each effect followed by its named settings."""
        rows = (row for base in self.keyed.values() for row in (base, *(msgspec.structs.replace(base, start=start) for start in base.effect.starts)))
        return MappingProxyType({row.key: row for row in rows})

    def offer(self, key: Identifier, /) -> Outcome[Offer]:
        """Returns the menu row of a key."""
        return present(tuple(self.offers), key, self.offers.get(key))

    def standalone(self, scene: bpy.types.Scene, /) -> Outcome[tuple[Offer, ...]]:
        """Returns the menu rows a picture alone can show, which need no render, no step before it and no chosen file."""
        offered = ((row, row.effect.seeded(scene) if row.start is None else Ok(row.start.record)) for row in self.offers.values() if not isinstance(row.effect.source, FromFile))
        rows = (record.map(lambda record, row=row: (row, record.standalone)) for row, record in offered)
        return accumulated(rows).map(lambda found: tuple(row for row, alone in found if alone))

    # --- [ORDER]

    def position[R: CompositorRecord](self, order: Sequence[Identifier | None], effect: CompositorEffect[R], /) -> int:
        """Returns the index an effect takes among others: ahead of the first later rank and of the groups that keep the end.

        `order` holds the key of each effect, `None` for one that belongs to nobody here.
        """
        rank = self.keyed[effect.kind].rank
        return next((index for index, key in enumerate(order) if key is not None and (key in self._tail or (key in self.keyed and self.keyed[key].rank > rank))), len(order))

    def check_order(self, order: Sequence[Identifier | None], subject: object, /) -> Outcome[None]:
        """Refuses an order in which an effect on scene-linear light comes after the picture is formed for a display."""
        formed = min((index for index, key in enumerate(order) if key in self.keyed and key not in self._scene_linear), default=len(order))
        crossed = any(key in self._scene_linear for key in order[formed:])
        return Error(Fault.of(Reason.OUTSIDE, subject, order, member="scene-linear effects ahead of image formation")) if crossed else Ok(None)

    @cached_property
    def _tail(self) -> frozenset[Identifier]:
        return frozenset(pinned.ownership.key for pinned in self.pinned if pinned.last)

    @cached_property
    def _scene_linear(self) -> frozenset[Identifier]:
        phases = () if self.closing is None else self.phases[: self.phases.index(self.keyed[self.closing.kind].phase)]
        return frozenset(kind for kind, row in self.keyed.items() if row.phase in phases)


class EffectSequence[O: bpy.types.Scene | bpy.types.Strip](msgspec.Struct, frozen=True, dict=True):
    """Compositor effects a scene or a strip runs one after another, by the catalog they come from and the namespace that owns their groups.

    Every operation takes effect at once and answers with a fault that leaves the holder as it was. A `scope` undoes a success
    too when it closes, except the removal of an effect, which Blender cannot take back.
    """

    holder: O
    catalog: EffectCatalog
    namespace: str

    # --- [HOLDER]

    @property
    def scene(self) -> bpy.types.Scene:
        """Scene that holds the effects."""
        match self.holder.id_data:
            case bpy.types.Scene() as scene:
                return scene
            case other:
                raise TypeError(other)

    @abstractmethod
    def settle(self, *, replacing: PlacedEffect | None = None, scope: ExitStack | None = None) -> Outcome[bool]:
        """Brings settings to what the effects in use need, excluding the one about to be replaced."""

    @property
    def _slots(self) -> bpy.types.SceneCompositorEffects | bpy.types.StripModifiers:
        match self.holder:
            case bpy.types.Scene(compositor_effects=effects):
                return effects
            case bpy.types.Strip(modifiers=modifiers):
                return modifiers
            case other:
                raise TypeError(other)

    @abstractmethod
    def _held[R: CompositorRecord](self, effect: CompositorEffect[R], owner: GroupUser | bpy.types.CompositorNodeGroup, /) -> PlacedEffect[R]:
        """The effect a slot runs."""

    @property
    def _order(self) -> tuple[Identifier | None, ...]:
        """Key of what each slot runs, `None` for one that belongs to nobody here."""
        kinds = {held.owner.name: held.effect.kind for held in self._slotted}
        return tuple(kinds.get(slot.name) for slot in self._slots)

    @abstractmethod
    def _added[R: CompositorRecord](self, effect: CompositorEffect[R], entry: Entry[R], index: int, name: str | None, scope: ExitStack | None, /) -> Outcome[PlacedEffect[R]]: ...

    @abstractmethod
    def _moved(self, name: str, index: int, /) -> Outcome[bool]: ...

    @abstractmethod
    def _copied(self, held: PlacedEffect, rollback: ExitStack, /) -> Outcome[GroupUser]:
        """Adds a copy of a slot after it, with its values, keyframes and drivers."""

    @abstractmethod
    def _removed(self, held: PlacedEffect, /) -> Outcome[None]:
        """Removes a slot with its keyframes and drivers."""

    # --- [READS]

    @overload
    def entries[R: CompositorRecord](self, effect: CompositorEffect[R], /) -> tuple[PlacedEffect[R], ...]: ...
    @overload
    def entries(self) -> tuple[PlacedEffect, ...]: ...
    def entries[R: CompositorRecord](self, effect: CompositorEffect[R] | None = None, /) -> tuple[PlacedEffect[R], ...] | tuple[PlacedEffect, ...]:
        """Returns the effects of the catalog in the order they run, those of one kind when given."""
        users = self.holder.compositor_effects if isinstance(self.holder, bpy.types.Scene) else group_users(self.holder)
        running = ((held, owner) for owner in users if (held := self.catalog.running(owner, self.namespace)) is not None)
        return tuple(starmap(self._held, running)) if effect is None else tuple(self._held(effect, owner) for held, owner in running if held.kind == effect.kind)

    def find(self, name: str, /) -> Outcome[PlacedEffect]:
        """Returns the effect of a name."""
        return present(self.holder, name, next((held for held in self.entries() if held.owner.name == name), None))

    def read(self) -> Outcome[dict[Name, Entry]]:
        """Reads every effect with all of its values by name, in the order they run."""
        return keyed((held.owner.name, held.read()) for held in self.entries())

    def refresh(self, evaluated: bpy.types.Scene | None = None, /) -> Outcome[bool]:
        """Writes the hidden inputs of every effect, from an evaluated copy of the scene when one is given, answering whether one changed."""
        return accumulated(held.refresh(evaluated) for held in self.entries()).map(any)

    def repair(self) -> Outcome[bool]:
        """Gives each effect a group of its own again, as Blender's own copies share one, answering whether any did not have one."""

        def isolated(held: PlacedEffect) -> Outcome[bool]:
            return held.group.bind(lambda before: held.isolate().map(lambda tree: tree != before))

        return completed(map(isolated, self.entries())).map(any)

    @property
    def _slotted(self) -> tuple[PlacedEffect, ...]:
        """Effects beside others, which an edit can move, copy and remove."""
        return tuple(held for held in self.entries() if self._slots.get(held.owner.name) == held.owner)

    def _slot(self, name: str, /) -> Outcome[PlacedEffect]:
        return self.find(name).filter_with(lambda held: self._slots.get(held.owner.name) == held.owner, lambda _: Fault.of(Reason.OUTSIDE, self.holder, name, member="an effect beside others"))

    # --- [EDITS]

    def place[R: CompositorRecord](self, entry: Entry[R], /, *, name: str | None = None, scope: ExitStack | None = None) -> Outcome[PlacedEffect[R]]:
        """Puts an effect at its place in the processing order, and makes it the active one of a scene.

        Where its rank takes one effect at a time, the one there changes to the entry. An effect of another kind goes, and
        leaves its position, flags, blend, masks and the keyframes on them, unless the entry states its own. In a scene, one that
        reads display color brings the effect that forms the picture for a display with it, as `SceneEffects.settle` does.

        Returns:
            The effect in place, or a fault that leaves what runs the effects as it was.
        """

        def placed(effect: CompositorEffect[R], rollback: ExitStack) -> Outcome[PlacedEffect[R]]:
            row = self.catalog.keyed[effect.kind]
            rival = next((held for held in self._slotted if self.catalog.keyed[held.effect.kind].rank == row.rank), None) if row.exclusive else None
            same = self._held(effect, rival.owner) if rival is not None and rival.effect.kind == effect.kind else None
            if rival is None:
                before = self._order
                index = self.catalog.position(before, effect)
                order = (*before[:index], effect.kind, *before[index:])
                made = self.catalog.check_order(order, effect.title).bind(lambda _: self._added(effect, entry, index, name, rollback))
            else:
                made = self._replaced(rival, effect, entry, name, rollback) if same is None else same.write(entry, scope=rollback).map(lambda _: same)
            replacing = rival if same is None else None

            def settled(held: PlacedEffect[R]) -> Outcome[PlacedEffect[R]]:
                ready = self.settle(replacing=replacing, scope=rollback)
                return ready.map(lambda _: held) if replacing is None else ready.bind(lambda _: self._dropped(replacing)).map(lambda _: held)

            result = commit(made.bind(settled), rollback, scope)
            return result if same is None else result.bind(lambda held: held.pruned(scope=scope))

        with ExitStack() as rollback:
            return self.catalog.find(entry).bind(lambda effect: placed(effect, rollback))

    def change[R: CompositorRecord](self, effect: CompositorEffect[R], edit: Callable[[R], Outcome[R]], /, *, scope: ExitStack | None = None) -> Outcome[PlacedEffect[R]]:
        """Edits the first effect of a kind as it is now, or places one from its first values where there is none."""
        held = next(iter(self.entries(effect)), None)
        return held.change(edit, scope=scope).map(lambda _: held) if held is not None else effect.seeded(self.scene).bind(edit).bind(lambda record: self.place(Entry(record), scope=scope))

    def move(self, name: str, toward: Toward | None = None, /) -> Outcome[bool]:
        """Moves an effect one step, or to its place in the processing order, answering whether it sat elsewhere."""

        def moved(held: PlacedEffect) -> Outcome[bool]:
            order, index = self._order, self._slots.find(name)
            others = (*order[:index], *order[index + 1 :])
            target = self.catalog.position(others, held.effect) if toward is None else toward.stepped(index, len(order))
            return self.catalog.check_order((*others[:target], held.effect.kind, *others[target:]), name).bind(lambda _: self._moved(name, target))

        return self._slot(name).bind(moved)

    def duplicate(self, source: str | PlacedEffect, /, *, scope: ExitStack | None = None) -> Outcome[PlacedEffect]:
        """Adds a copy after an effect of a name, or places one of an effect that runs elsewhere, with a group, values, keyframes and drivers of its own.

        An effect of another scene, a strip or a layer takes its place in the processing order. The nodes an artist put in its group stay there.

        Returns:
            The copy.
        """

        def brought(origin: PlacedEffect, entry: Entry) -> Outcome[PlacedEffect]:
            with ExitStack() as rollback:
                leads = {key: key for key in origin.effect.controls(entry)}
                made = self.place(entry.duplicated(), scope=rollback).bind(lambda held: held.copy_keyframes(origin, leads).map(lambda _: held))
                return commit(made, rollback, scope)

        def copied(held: PlacedEffect) -> Outcome[PlacedEffect]:
            if self.catalog.keyed[held.effect.kind].exclusive:
                return Error(Fault.of(BlenderReason.TAKEN, held.effect.title, member="one effect at a time"))
            with ExitStack() as rollback:
                made = self._copied(held, rollback).map(lambda owner: msgspec.structs.replace(held, owner=owner))
                apart = made.bind(lambda copy: copy.isolate(scope=rollback).bind(lambda _: copy.change(lambda record: Ok(record.duplicated()), scope=rollback)).map(lambda _: copy))
                return commit(apart, rollback, scope)

        return self._slot(source).bind(copied) if isinstance(source, str) else source.read().bind(partial(brought, source))

    def remove(self, name: str, /) -> Outcome[None]:
        """Removes an effect with its keyframes, drivers and group, and gives back the settings it held."""
        return self.clear((name,)).map(lambda _: None)

    def clear(self, names: Iterable[str], /) -> Outcome[bool]:
        """Removes the effects of these names together and then settles what stays, answering whether anything changed."""
        return accumulated(self._slot(name).bind(self._dropped) for name in names).bind(lambda gone: self.settle().map(lambda settled: settled or bool(gone)))

    def _replaced[R: CompositorRecord](self, rival: PlacedEffect, effect: CompositorEffect[R], entry: Entry[R], name: str | None, rollback: ExitStack, /) -> Outcome[PlacedEffect[R]]:
        def inherited(prior: Entry) -> Entry[R]:
            blend = prior.blend if entry.blend is None and effect.mix is not Mix.REPLACE and rival.effect.mix is not Mix.REPLACE else entry.blend
            return msgspec.structs.replace(entry, blend=blend, enables=prior.enables if entry.enables is None else entry.enables)

        def animated(made: PlacedEffect[R], wanted: Entry[R]) -> Outcome[PlacedEffect[R]]:
            kept = () if entry.blend is not None or wanted.blend is None else (key for key, _ in controls(wanted.blend, Entry.blend))
            return made.copy_keyframes(rival, {key: key for key in kept}).map(lambda _: made)

        index = self._slots.find(rival.owner.name)
        return rival.read().map(inherited).bind(lambda wanted: self._added(effect, wanted, index, name, rollback).bind(partial(animated, wanted=wanted)))

    def _dropped(self, held: PlacedEffect, /) -> Outcome[None]:
        return held.group.bind(lambda tree: self._removed(held).bind(lambda _: Ok(None) if tree.users else remove_ids((tree,)).map(lambda _: None)))


@final
class SceneEffects(EffectSequence[bpy.types.Scene], frozen=True, dict=True):
    """Compositor effects of one scene, with the settings they hold on it."""

    @override
    def _held[R: CompositorRecord](self, effect: CompositorEffect[R], owner: GroupUser | bpy.types.CompositorNodeGroup, /) -> PlacedEffect[R]:
        return PlacedEffect(effect=effect, scene=self.holder, owner=owner, namespace=self.namespace)

    @property
    @override
    def _order(self) -> tuple[Identifier | None, ...]:
        tags = tagged(self.scene, self.namespace)
        return tuple(tags[owner].key if owner in tags else None for owner in self.scene.compositor_effects)

    @override
    def _added[R: CompositorRecord](self, effect: CompositorEffect[R], entry: Entry[R], index: int, name: str | None, scope: ExitStack | None, /) -> Outcome[PlacedEffect[R]]:
        def attached(tree: bpy.types.NodeTree, rollback: ExitStack) -> Outcome[PlacedEffect[R]]:
            enables = effect.enables if entry.enables is None else entry.enables
            made = add_effect(self.scene, tree, name=effect.title if name is None else name, index=index, enables=enables, scope=rollback)
            return made.map(lambda owner: self._held(effect, owner))

        return place_group(effect, entry, self.scene, self.namespace, attached, scope=scope)

    @override
    def _moved(self, name: str, index: int, /) -> Outcome[bool]:
        return move_effect(self.scene, self.scene.compositor_effects[name], index)

    @override
    def _copied(self, held: PlacedEffect, rollback: ExitStack, /) -> Outcome[GroupUser]:
        return duplicate_effect(self.scene, self.scene.compositor_effects[held.owner.name], scope=rollback)

    @override
    def _removed(self, held: PlacedEffect, /) -> Outcome[None]:
        return remove_effect(self.scene, self.scene.compositor_effects[held.owner.name])

    # --- [RECIPES]

    def write(self, recipe: Mapping[Name, Entry], /, *, locks: Mapping[Name, frozenset[str]] = MappingProxyType({}), scope: ExitStack | None = None) -> Outcome[bool]:
        """Gives the effects of these names the entries of a recipe in its order, and adds those the scene lacks at their place in the processing order.

        `locks` names what stays as it is: an input by its key, a flag by its path, a whole effect by an empty one. Effects the recipe leaves out stay.

        Returns:
            Whether anything changed, or a fault that leaves the scene as it was.
        """

        def offered(current: Mapping[Name, Entry]) -> Outcome[bool]:
            desired = merged(current, recipe, locks)
            requested = {name: desired[name] for name in recipe if "" not in locks.get(name, ())}
            if all(entry == current.get(name) for name, entry in requested.items()) and tuple(name for name in desired if name in current) == tuple(current):
                return Ok(False)
            named = Descriptor.of(bpy.types.SceneCompositorEffect, "name", bpy.types.StringProperty).prop
            names = accumulated(
                storable(named, name).bind(
                    lambda _: Error(Fault.of(BlenderReason.TAKEN, name, member=self.scene.compositor_effects)) if name not in current and name in self.scene.compositor_effects else Ok(None)
                )
                for name in requested
            )
            with keeping_active(self.scene), ExitStack() as rollback:
                brought = names.bind(lambda _: completed(self._brought(name, entry, rollback) for name, entry in requested.items()))
                return commit(brought.bind(lambda _: self._arranged(requested, rollback)).bind(lambda _: self.settle(scope=rollback)), rollback, scope).map(lambda _: True)

        return self.read().bind(offered)

    def _brought(self, name: Name, entry: Entry, rollback: ExitStack, /) -> Outcome[PlacedEffect]:
        def brought(effect: CompositorEffect) -> Outcome[PlacedEffect]:
            held = next((held for held in self.entries() if held.owner.name == name), None)
            if held is None:
                return self._added(effect, entry, self.catalog.position(self._order, effect), name, rollback)
            if held.effect.kind == effect.kind:
                return held.write(entry, scope=rollback).map(lambda _: held)
            index = self.scene.compositor_effects.find(name)
            return self._dropped(held).bind(lambda _: self._added(effect, entry, index, name, rollback))

        return self.catalog.find(entry).bind(brought)

    def _arranged(self, desired: Iterable[Name], rollback: ExitStack, /) -> Outcome[None]:
        """Puts the effects of these names in this order into the places they hold together, every other staying where it is."""
        effects = self.scene.compositor_effects
        before = tuple(effect.name for effect in effects)
        target = _ordered(before, desired)
        rollback.callback(lambda: accumulated(move_effect(self.scene, effects[name], index) for index, name in enumerate(before) if name in effects))
        return completed(move_effect(self.scene, effects[name], index) for index, name in enumerate(target)).map(lambda _: None)

    # --- [SCENE]

    @override
    def settle(self, *, replacing: PlacedEffect | None = None, scope: ExitStack | None = None) -> Outcome[bool]:
        """Brings the settings effects hold on the scene and on the cameras to what the ones in use need.

        The effect being replaced stays in its slot until the settings succeed but contributes no settings.
        Where one of them reads display color and nothing forms the picture, the effect that does comes in ahead of it. It starts from the view of the scene, so the picture looks as it did.

        Returns:
            Whether anything changed, or a fault that leaves the scene as it was.
        """
        closing = self.catalog.closing
        leaving = None if replacing is None else replacing.owner

        def held(within: ExitStack | None) -> Outcome[bool]:
            users = self.scene.compositor_effects if self.scene.is_editable else ()
            trees = nested(user.node_group for user in users if user != leaving and user.node_group is not None)
            kinds = frozenset(tag.key for tree in trees for tag in OwnershipTag.read(self.namespace, tree).to_list())
            return hold_settings(self.scene, self.namespace, (effect.holds for effect in self.catalog.effects if effect.kind in kinds), scope=within)

        if closing is None or not self.scene.is_editable or not self.catalog.unformed(placed.effect.kind for placed in self.entries() if placed.owner != leaving):
            return held(scope)
        with keeping_active(self.scene), ExitStack() as rollback:
            viewed = held(rollback).bind(lambda _: closing.seeded(self.scene))
            formed = viewed.bind(lambda record: self._added(closing, Entry(record), self.catalog.position(self._order, closing), None, rollback))
            return commit(formed.bind(lambda _: held(rollback)), rollback, scope).map(lambda _: True)

    @override
    def remove(self, name: str, /) -> Outcome[None]:
        """Removes an effect with its keyframes, drivers and group, and gives back the settings it held.

        Returns:
            Nothing, or a fault, as for the one effect that forms the picture for a display while others read it there.
        """
        kinds = {held.owner.name: held.effect.kind for held in self.entries()}
        staying = {other: kind for other, kind in kinds.items() if other != name}
        readers = ", ".join(other for other, kind in staying.items() if self.catalog.reads_display(kind))
        needed = self.catalog.unformed(staying.values()) and not self.catalog.unformed(kinds.values())
        return Error(Fault.of(BlenderReason.REFUSED, name, f"{readers} read the picture it forms")) if needed else super().remove(name)

    @override
    def repair(self) -> Outcome[bool]:
        """Gives each effect a group of its own again, and puts back a group that keeps an end of the stack, answering whether anything changed."""

        def restored(pinned: Pinned) -> Outcome[bool]:
            groups = tuple(group for group, _ in pinned.ownership.blocks(self.namespace, source=self.scene))
            if not groups or any(effect.node_group in groups for effect in self.scene.compositor_effects):
                return Ok(False)
            with keeping_active(self.scene):
                return add_effect(self.scene, groups[0], name=pinned.named, index=None if pinned.last else 0, enables=pinned.enables).map(lambda _: True)

        return super().repair().bind(lambda isolated: completed(map(restored, self.catalog.pinned)).map(lambda found: isolated or any(found)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def duplicate_effect(scene: bpy.types.Scene, effect: bpy.types.SceneCompositorEffect, /, *, scope: ExitStack | None = None) -> Outcome[bpy.types.SceneCompositorEffect]:
    """Adds a copy right after an effect, with its group, input values, flags, keyframes and drivers."""

    def animated(copy: bpy.types.SceneCompositorEffect) -> Outcome[bpy.types.SceneCompositorEffect]:
        cleared = clear_animation(copy, shared=False)
        return cleared.bind(lambda _: copy_animation(effect, copy)).bind(lambda _: move_effect(scene, copy, effects.find(effect.name) + 1)).map(lambda _: copy)

    effects = scene.compositor_effects
    with bpy.context.temp_override(scene=scene), ExitStack() as rollback:
        made = call_operator(bpy.ops.scene.duplicate_compositor_effect, {"name": effect.name}).map(lambda _: effects[-1])
        return commit(remove_on_exit(rollback, lambda copy: unwrap(remove_effect(scene, copy)), made).bind(animated), rollback, scope)


@contextmanager
def keeping_active(scene: bpy.types.Scene, /) -> Generator[None]:
    """Gives the active effect back its place after effects were added or removed, unless it is gone."""
    effects = scene.compositor_effects
    before = next((effect.name for effect in effects if effect.is_active), None)
    try:
        yield
    finally:
        held = None if before is None else effects.get(before)
        if held is not None and not held.is_active:
            effects.active = held


def strip_key(kind: Identifier, /, *, whole: bool) -> Identifier:
    """Ownership key for a compositor strip or a modifier on one."""
    return item_key(kind, "strip_effect" if whole else "strip")


def merged(current: Mapping[Name, Entry], recipe: Mapping[Name, Entry], locks: Mapping[Name, frozenset[str]] = MappingProxyType({}), /) -> dict[Name, Entry]:
    """Returns the effects a sparse recipe leaves, in the order it gives those it names.

    An effect under the empty path stays whole, and on the others each input and flag `locks` names keeps its value.
    """

    def kept(prior: Entry, entry: Entry, paths: frozenset[str]) -> Entry:
        held = {key: part.value for key, part in (*controls(prior.record), *controls(prior.blend or Blend(), Entry.blend)) if key in paths}
        flags = prior.enables if entry.enables is None else entry.enables
        blend = prior.blend if entry.blend is None else replace_controls(entry.blend, held, Entry.blend)
        enables = None if flags is None or prior.enables is None else frozenset(flag for flag in Enabled if flag in (prior.enables if flag.descriptor.path in paths else flags))
        record = replace_controls(entry.record, held) if type(prior.record) is type(entry.record) else entry.record
        return Entry(record, blend=blend, enables=enables, key=entry.key)

    changed = {name: kept(current[name], entry, paths) if name in current else entry for name, entry in recipe.items() for paths in (locks.get(name, frozenset()),) if "" not in paths}
    arranged = _ordered(current, (name for name in changed if name in current))
    return {name: current[name] for name in arranged} | changed


def _offers[R: CompositorRecord](effect: CompositorEffect, kind: type[R], /) -> TypeGuard[CompositorEffect[R]]:
    return effect.record is kind


def _ordered(current: Iterable[Name], desired: Iterable[Name], /) -> tuple[Name, ...]:
    """Reorders the named slots together, leaving the others in place."""
    names = dict.fromkeys(desired)
    ordered = iter(names)
    return tuple(next(ordered) if name in names else name for name in current)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectCatalog", "EffectSequence", "Offer", "Phase", "SceneEffects", "merged"]
