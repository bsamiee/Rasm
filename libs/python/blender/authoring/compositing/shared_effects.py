"""Effects several scenes take from one of them, each scene keeping what was changed in it alone."""

from collections.abc import Hashable, Iterable, Mapping
from contextlib import ExitStack
from functools import partial
from types import GenericAlias, MappingProxyType
from typing import ClassVar

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.registration.declarations import Declaration
from rasm.compositing.color.working_space import converted
from rasm.compositing.effects.catalog import EffectCatalog
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Entry
from rasm.compositing.effects.locks import ENTRY_LOCKS
from rasm.compositing.panels.layer_stack import LayerStackEditor
from rasm.compositing.stacks.layers import filled, LayerStack, NodeSource, structure, TITLE, values
from rasm.compositing.stacks.store import copy_node, PlacedStack, SceneStacks
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.nodes.settings.contents import EditorSettings
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import Identifier, Name
from rasm.records.transactions import commit
from rasm.render.compositor_effects import Enabled

# --- [TYPES] ----------------------------------------------------------------------------


class EffectValues[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, kw_only=True):
    """Effects of a scene by name in stack order, the layer stack that runs with its evaluations, and the look picked for it, with every value a person can change."""

    effects: Mapping[Name, Entry[R]] = MappingProxyType({})
    stack: LayerStack[R] | None = None
    enables: frozenset[Enabled] = frozenset(Enabled)
    look: tuple[str, int] | None = None
    working_space: str = "lin_rec709_scene"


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

    def stored(self, addon: Addon) -> RecordProperty[EffectValues]:
        """Names where a scene keeps the effects it last took."""
        return RecordProperty.of(addon.manifest.id, self.key, msgspec.msgpack.Decoder(GenericAlias(EffectValues, (self.catalog.form,))))

    # --- [READS]

    def taken(self, addon: Addon, scene: bpy.types.Scene) -> Outcome[Option[EffectValues]]:
        """Reads the effects a scene last took, their colors in the working space the file has now, as those of the scene are."""

        def current(held: EffectValues) -> Outcome[Option[EffectValues]]:
            return converted(held, held.working_space, bpy.data.colorspace.working_space_interop_id, PyOpenColorIO.GetCurrentConfig()).map(Some)

        return self.stored(addon).read(scene).bind(lambda found: found.map(current).default_value(Ok(NOTHING)))

    def read(self, addon: Addon, scene: bpy.types.Scene) -> Outcome[EffectValues]:
        """Reads the effects, layer stack and look of a scene."""
        stack = self.editor.stacks(addon, scene).find().to_option().to_optional()
        return combined(
            self.editor.commands.on(addon, scene).read(), Ok(None) if stack is None else stack.read(), self.editor.looking.read(addon, scene).map(lambda pick: (pick.look, pick.strength))
        ).map(
            lambda effects, layers, look: EffectValues(
                effects=effects, stack=layers, enables=frozenset(Enabled) if stack is None else Enabled.read(stack.owner), look=look, working_space=bpy.data.colorspace.working_space_interop_id
            )
        )

    def remembered(self, addon: Addon, source: bpy.types.Scene, target: bpy.types.Scene) -> Outcome[None]:
        """Counts what a scene holds as taken from `source`, for a copy of the whole scene, which brings its effects along."""
        return self.read(addon, source).bind(partial(self.stored(addon).write, target))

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

        def onto(held: EffectValues, target: bpy.types.Scene) -> Outcome[EffectCopy]:
            def joined(current: EffectValues, stored: Option[EffectValues]) -> Outcome[EffectCopy]:
                taken = taken_or_matching(stored, held, current) if keep_changes else current
                shared = ((name, taken.effects.get(name, current.effects[name]), entry, current.effects[name]) for name, entry in held.effects.items() if name in current.effects)
                entries = accumulated(joined_entry(self.catalog, prior, entry, own).map(lambda found, name=name: (name, found)) for name, prior, entry, own in shared)
                return combined(entries.map(dict[Name, Entry]), joined_stack(self.catalog, taken.stack, held.stack, current.stack)).bind(
                    lambda effects, stack: self._written(addon, (source, held), (target, current), taken, effects, stack)
                )

            return combined(self.read(addon, target), self.taken(addon, target)).bind(joined)

        return tuple(self.read(addon, source).bind(partial(onto, target=target)) for target in targets if target != source)

    def _written(
        self, addon: Addon, source: tuple[bpy.types.Scene, EffectValues], target: tuple[bpy.types.Scene, EffectValues], taken: EffectValues, shared: Mapping[Name, Entry], stack: LayerStack | None, /
    ) -> Outcome[EffectCopy]:
        (origin, held), (scene, current) = source, target
        own, effects = current.effects, self.editor.commands.on(addon, scene)
        following = {name: shared.get(name, entry) for name, entry in held.effects.items() if name in own or name not in taken.effects}
        arranged = tuple(filter(following.__contains__, own)) == tuple(filter(following.__contains__, taken.effects))
        recipe = following if arranged else {name: following[name] for name in dict.fromkeys((*own, *following)) if name in following}
        dropped = tuple(name for name, value in own.items() if name not in held.effects and value == taken.effects.get(name))
        enables = joined_flags(taken.enables, held.enables, current.enables)
        look = held.look if current.look == taken.look else current.look
        rewritten = any(value != own.get(name) for name, value in recipe.items()) or tuple(filter(own.__contains__, recipe)) != tuple(filter(recipe.__contains__, own))
        restacked = stack is not None and (stack != current.stack or enables != current.enables)
        stacks = partial(self.editor.stacks, addon)
        with ExitStack() as rollback:
            wrote = (
                ENTRY_LOCKS
                .read(addon, scene)
                .bind(lambda locks: effects.write(recipe, locks=locks.held, scope=rollback) if rewritten else Ok(False))
                .bind(lambda _: copy_layers(stacks(origin), stacks(scene), stack, enables, scope=rollback) if stack is not None and restacked else Ok(None))
            )
            placed = commit(wrote, rollback)
        return (
            placed
            .bind(lambda _: accumulated(map(effects.remove, dropped)))
            .bind(lambda _: Ok(False) if look is None or look == current.look else self.editor.pick(addon, scene, *look))
            .bind(lambda _: self.stored(addon).write(scene, held))
            .map(
                lambda _: EffectCopy(
                    changed=rewritten or bool(dropped) or restacked or look != current.look,
                    kept=(*(name for name, value in recipe.items() if value != held.effects[name]), *((TITLE,) if stack is not None and held.stack is not None and stack != held.stack else ())),
                )
            )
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


def copy_layers(source: SceneStacks, target: SceneStacks, stack: LayerStack, enables: frozenset[Enabled], /, *, scope: ExitStack | None = None) -> Outcome[None]:
    """Gives a scene these layers in a stack of its own, a layer it lacks with its source node as the other scene has it."""

    def written(held: PlacedStack, origin: PlacedStack | None, rollback: ExitStack) -> Outcome[bool]:
        def noded(tree: bpy.types.NodeTree, prior: LayerStack, sources: bpy.types.NodeTree | None) -> Outcome[tuple[bool, ...]]:
            known = frozenset(layer.key for layer in prior.layers)
            fresh = tuple(layer.node for layer in stack.layers if isinstance(layer.source, NodeSource) and layer.key not in known)
            return Ok(()) if sources is None else accumulated(copy_node(sources, tree, key, key, held.namespace, scope=rollback) for key in fresh)

        nodes = combined(held.group, held.structure(), Ok(None) if origin is None else origin.group).bind(noded)
        return nodes.bind(lambda _: held.write(stack, scope=rollback)).bind(lambda _: Enabled.write(held.owner, enables))

    with ExitStack() as rollback:
        placed = target.find().map(Ok).default_with(lambda _: target.add(scope=rollback))
        return commit(placed.bind(lambda held: written(held, source.find().to_option().to_optional(), rollback)).map(lambda _: None), rollback, scope)


def taken_or_matching(taken: Option[EffectValues], source: EffectValues, own: EffectValues, /) -> EffectValues:
    """Returns the effects a scene last took. One that never took any counts those it shares with the source as taken, so a first copy brings them all and removes none."""
    return taken.default_with(
        lambda: msgspec.structs.replace(own, effects={name: value for name, value in own.effects.items() if name in source.effects}, stack=None if source.stack is None else own.stack)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectCopy", "SharedEffects"]
