"""Effects several scenes take from one of them, each scene keeping what was changed in it alone."""

from collections.abc import Hashable, Iterable, Mapping
from contextlib import ExitStack
from functools import partial
from types import GenericAlias
from typing import ClassVar

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.registration.declarations import Declaration
from rasm.compositing.effects.catalog import EffectCatalog
from rasm.compositing.effects.declaration import CompositorEffect, Entry
from rasm.compositing.effects.locks import ENTRY_LOCKS
from rasm.compositing.panels.layer_stack import LayerStackEditor
from rasm.compositing.stacks.layers import filled, LayerStack, NodeSource, structure, TITLE, values
from rasm.compositing.stacks.looks import Look, SceneLook
from rasm.compositing.stacks.store import copy_node, PlacedStack, SceneStacks
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.nodes.settings.contents import EditorSettings
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import Identifier, Name
from rasm.records.transactions import commit
from rasm.render.compositor_effects import Enabled

# --- [TYPES] ----------------------------------------------------------------------------

type Held = tuple[SceneLook, tuple[str, int]]
"""Finish of a scene, and the look picked for its layer stack with the strength."""


class EffectCopy(msgspec.Struct, frozen=True, kw_only=True):
    """What a copy did to one scene: whether anything in it changed, and the effects still holding a value of their own."""

    changed: bool
    kept: tuple[Name, ...] = ()


class SharedEffects(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Copies the effects of one scene to others, leaving alone what was changed in each of them since its last copy.

    A scene remembers the effects it last took. A value it still holds as taken follows the source, and any other is its own.
    Hidden inputs, which each scene writes from its own camera and output, are never copied, nor are keyframes.
    """

    editor: LayerStackEditor
    key: ClassVar[Identifier] = "shared_effects"

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Registers the stacks and looks a scene holds."""
        return (self.editor,)

    @property
    def catalog(self) -> EffectCatalog:
        """Effects the scenes take."""
        return self.editor.commands.catalog

    def stored(self, addon: Addon) -> RecordProperty[tuple[Look[SceneLook], tuple[str, int]]]:
        """Names where a scene keeps the finish it last took, in the working space of that time."""
        look = GenericAlias(Look, (GenericAlias(SceneLook, (self.catalog.form,)),))
        return RecordProperty.of(addon.manifest.id, self.key, msgspec.msgpack.Decoder(GenericAlias(tuple, (look, tuple[str, int]))))

    # --- [READS]

    def taken(self, addon: Addon, scene: bpy.types.Scene) -> Outcome[Option[Held]]:
        """Reads the finish a scene last took, its colors in the working space the file has now, as those of the scene are."""

        def current(look: Look[SceneLook], picked: tuple[str, int]) -> Outcome[Option[Held]]:
            return look.converted().map(lambda held: Some((held, picked)))

        return self.stored(addon).read(scene).bind(lambda found: found.map(lambda held: current(*held)).default_value(Ok(NOTHING)))

    def read(self, addon: Addon, scene: bpy.types.Scene) -> Outcome[Held]:
        """Reads the finish of a scene and the look picked for its stack."""
        picked = self.editor.looking.read(addon, scene).map(lambda pick: (pick.look, pick.strength))
        return combined(SceneLook.read(self.editor.commands.on(addon, scene)), picked).outcome

    def remember(self, addon: Addon, scene: bpy.types.Scene, held: Held, /) -> Outcome[None]:
        """Keeps what a scene took."""
        return self.stored(addon).write(scene, (Look.of(held[0]), held[1]))

    def remembered(self, addon: Addon, source: bpy.types.Scene, target: bpy.types.Scene) -> Outcome[None]:
        """Counts what a scene holds as taken from `source`, for a copy of the whole scene, which brings its effects along."""
        return self.read(addon, source).bind(partial(self.remember, addon, target))

    # --- [COPIES]

    def copied(self, addon: Addon, source: bpy.types.Scene, targets: tuple[bpy.types.Scene, ...], *, keep_changes: bool = True) -> tuple[Outcome[EffectCopy], ...]:
        """Copies the effects of `source` to each target, in order.

        Args:
            addon: Add-on that placed the effects.
            source: Scene whose effects the others take.
            targets: Scenes taking them. Entry locks of each hold.
            keep_changes: Whether a value changed in a target stays. Without it a target ends with the source's effects alone.

        Returns:
            One outcome per target. A target that refuses its copy leaves the others copied.
        """

        def onto(held: Held, target: bpy.types.Scene) -> Outcome[EffectCopy]:
            def joined(current: Held, stored: Option[Held]) -> Outcome[EffectCopy]:
                taken = stored.default_with(lambda: (matching(held[0], current[0]), current[1])) if keep_changes else current
                (before, _), (theirs, _), (own, _) = taken, held, current
                shared = ((name, before.effects.get(name, own.effects[name]), entry, own.effects[name]) for name, entry in theirs.effects.items() if name in own.effects)
                entries = accumulated(joined_entry(self.catalog, prior, entry, mine).map(lambda found, name=name: (name, found)) for name, prior, entry, mine in shared)
                return combined(entries.map(dict[Name, Entry]), joined_stack(self.catalog, before.stack, theirs.stack, own.stack)).bind(
                    lambda effects, stack: self._written(addon, (source, target), taken, held, current, SceneLook(effects=effects, stack=stack))
                )

            return combined(self.read(addon, target), self.taken(addon, target)).bind(joined)

        return tuple(self.read(addon, source).bind(partial(onto, target=target)) for target in targets if target != source)

    def _written(self, addon: Addon, scenes: tuple[bpy.types.Scene, bpy.types.Scene], taken: Held, held: Held, current: Held, shared: SceneLook, /) -> Outcome[EffectCopy]:
        (origin, scene), effects = scenes, self.editor.commands.on(addon, scenes[1])
        (before, picked), (theirs, wanted), (mine, shown) = taken, held, current
        own, stack = mine.effects, shared.stack
        following = {name: shared.effects.get(name, entry) for name, entry in theirs.effects.items() if name in own or name not in before.effects}
        arranged = tuple(filter(following.__contains__, own)) == tuple(filter(following.__contains__, before.effects))
        recipe = following if arranged else {name: following[name] for name in dict.fromkeys((*own, *following)) if name in following}
        dropped = tuple(name for name, value in own.items() if name not in theirs.effects and value == before.effects.get(name))
        enables = joined_flags(before.enables, theirs.enables, mine.enables)
        look = wanted if shown == picked else shown
        rewritten = any(value != own.get(name) for name, value in recipe.items()) or tuple(filter(own.__contains__, recipe)) != tuple(filter(recipe.__contains__, own))
        restacked = stack is not None and (stack != mine.stack or enables != mine.enables)
        stacks = partial(self.editor.stacks, addon)
        with ExitStack() as rollback:
            wrote = (
                ENTRY_LOCKS
                .read(addon, scene)
                .bind(lambda locks: effects.write(recipe, locks=locks.held, scope=rollback) if rewritten else Ok(False))
                .bind(lambda _: copy_layers(stacks(origin), stacks(scene), stack, enables, scope=rollback) if stack is not None and restacked else Ok(None))
            )
            placed = commit(wrote, rollback)
        kept = (*(name for name, value in recipe.items() if value != theirs.effects[name]), *((TITLE,) if stack is not None and theirs.stack is not None and stack != theirs.stack else ()))
        return (
            placed
            .bind(lambda _: accumulated(map(effects.remove, dropped)))
            .bind(lambda _: Ok(False) if look == shown else self.editor.pick(addon, scene, *look))
            .bind(lambda _: self.remember(addon, scene, held))
            .map(lambda _: EffectCopy(changed=rewritten or bool(dropped) or restacked or look != shown, kept=kept))
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def followed[K: Hashable, V](taken: Mapping[K, V], source: Mapping[K, V], own: Mapping[K, V], /) -> dict[K, V]:
    """Joins two later states of one mapping: keys `own` still holds as taken go as they are in `source`, and every other stays."""
    return {key: held[key] for key in dict.fromkeys((*source, *own)) for held in (source if (key in own) == (key in taken) and (key not in own or own[key] == taken[key]) else own,) if key in held}


def joined_flags(taken: Iterable[Enabled] | None, source: Iterable[Enabled] | None, own: Iterable[Enabled] | None, /) -> frozenset[Enabled]:
    """Joins two later states of the evaluations that run an effect, one by one."""
    states = (frozenset(Enabled if state is None else state) for state in (taken, source, own))
    return frozenset(flag for flag, enabled in followed(*({flag: flag in state for flag in Enabled} for state in states)).items() if enabled)


def joined_entry(catalog: EffectCatalog, taken: Entry, source: Entry, own: Entry, /) -> Outcome[Entry]:
    """Joins two later states of one effect control by control, a curve or ramp whole. An effect exchanged for another kind goes whole."""
    if len({type(state.record) for state in (taken, source, own)}) > 1:
        return Ok(source if own == taken else own)

    def joined(effect: CompositorEffect) -> Outcome[Entry]:
        shape = effect.structure(source if effect.structure(own) == effect.structure(taken) else own)
        held = effect.filled(shape, followed(*(effect.values(state) for state in (taken, source, own))))
        return held.map(lambda entry: msgspec.structs.replace(entry, enables=joined_flags(taken.enables, source.enables, own.enables)))

    return catalog.find(type(own.record)).bind(joined)


def joined_stack(catalog: EffectCatalog, taken: LayerStack | None, source: LayerStack | None, own: LayerStack | None, /) -> Outcome[LayerStack | None]:
    """Joins two later states of a layer stack input by input, one removed on either side staying away unless it was changed on the other."""
    if source is None:
        return Ok(own if own is None or own != taken else LayerStack())
    if own is None:
        return Ok(source if taken is None else None)
    states = (own if taken is None else taken, source, own)

    def joined(shapes: tuple[LayerStack, ...], held: tuple[Mapping[Identifier, Value | EditorSettings], ...]) -> Outcome[LayerStack]:
        before, theirs, ours = shapes
        return filled(theirs if ours == before else ours, followed(*held), catalog)

    return combined(accumulated(structure(state, catalog) for state in states), accumulated(values(state, catalog) for state in states)).bind(joined)


def copy_layers(source: SceneStacks, target: SceneStacks, stack: LayerStack, enables: frozenset[Enabled], /, *, scope: ExitStack | None = None) -> Outcome[bool]:
    """Gives a scene these layers in a stack of its own, a layer it lacks with its source node as the other scene has it."""

    def noded(held: PlacedStack, origin: PlacedStack, rollback: ExitStack) -> Outcome[object]:
        def copied(tree: bpy.types.NodeTree, prior: LayerStack, sources: bpy.types.NodeTree) -> Outcome[tuple[bool, ...]]:
            known = frozenset(layer.key for layer in prior.layers)
            fresh = (layer.node for layer in stack.layers if isinstance(layer.source, NodeSource) and layer.key not in known)
            return accumulated(copy_node(sources, tree, key, key, held.namespace, scope=rollback) for key in fresh)

        return combined(held.group, held.structure(), origin.group).bind(copied)

    with ExitStack() as rollback:
        placed = target.find().map(Ok).default_with(lambda _: target.add(scope=rollback))
        nodes = source.find().map(lambda origin: placed.bind(lambda held: noded(held, origin, rollback))).default_with(lambda _: placed)
        return commit(nodes.bind(lambda _: target.write(stack, enables=enables, scope=rollback)), rollback, scope)


def matching(source: SceneLook, own: SceneLook, /) -> SceneLook:
    """Returns what a scene that never took any effect shares with a source by name, so that a first copy brings every effect and removes none."""
    return msgspec.structs.replace(own, effects={name: value for name, value in own.effects.items() if name in source.effects}, stack=None if source.stack is None else own.stack)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectCopy", "SharedEffects"]
