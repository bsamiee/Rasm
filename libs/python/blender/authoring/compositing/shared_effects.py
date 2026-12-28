"""Effects several scenes take from one of them, each scene keeping what was changed in it alone."""

from collections.abc import Hashable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import chain, starmap
from types import GenericAlias, MappingProxyType
from typing import ClassVar

import bpy
from expression import Ok, Option, Some
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.registration.declarations import Declaration
from rasm.compositing.effects.inputs import captured, input_sockets, regrouped, restored, snapshot
from rasm.compositing.effects.presets import applied, recorded, Valued
from rasm.compositing.effects.records import CompositorRecord, Entry
from rasm.compositing.panels.layer_stack import LayerStackEditor
from rasm.compositing.stacks.layers import LayerStack, TITLE
from rasm.compositing.stacks.store import LayerStackService
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.rna.paths import prefixes
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.nodes.trees.keys import KeyedTree
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import Identifier, Name
from rasm.records.iterables import grouped
from rasm.records.trees import Node
from rasm.render.compositor_effects import COLOR_INPUT, Enabled
from rasm.render.sets.locks import ENTRY_LOCKS

# --- [TYPES] ----------------------------------------------------------------------------


class EffectValues[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, kw_only=True):
    """Effects of a scene by name in stack order, its layer stack and the look picked for it, with every value a person can change."""

    effects: Mapping[Name, Valued[Entry[R]]] = MappingProxyType({})
    stack: Valued[LayerStack[R]] | None = None
    look: tuple[str, int] | None = None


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

    def stored(self, addon: Addon) -> RecordProperty[EffectValues]:
        """Names where a scene keeps the effects it last took."""
        return RecordProperty.of(addon.manifest.id, self.key, msgspec.msgpack.Decoder(GenericAlias(EffectValues, (self.editor.stacks.rows.form,))))

    # --- [READS]

    def read(self, addon: Addon, scene: bpy.types.Scene) -> Outcome[EffectValues]:
        """Reads the effects, layer stack and look of a scene."""

        def shown(name: Name, held: Valued[Entry]) -> Outcome[tuple[Name, Valued[Entry]]]:
            return visible(addon, scene.compositor_effects[name], held.captured.default_with(lambda: snapshot({}))).map(lambda values: (name, msgspec.structs.replace(held, values=values)))

        def stacked(service: LayerStackService) -> Outcome[Valued[LayerStack] | None]:
            match service.head(scene):
                case Ok((entry, tree)):
                    values = captured(addon, entry).bind(partial(visible, addon, entry))
                    enables = frozenset(flag for flag in Enabled if flag.descriptor.read(entry) is True)
                    return combined(service.read(tree), values).map(lambda stack, held: Valued(stack, values=held, enables=enables))
                case _:
                    return Ok(None)

        return combined(
            recorded(self.editor.stacks.rows, addon, scene).bind(lambda held: accumulated(starmap(shown, held.items()))),
            self.editor.stacks.bound(addon).bind(stacked),
            self.editor.looking.read(addon, scene).map(lambda pick: (pick.look, pick.strength)),
        ).map(lambda effects, stack, look: EffectValues(effects=dict(effects), stack=stack, look=look))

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
            return combined(self.read(addon, target), self.stored(addon).read(target)).bind(
                lambda current, taken: self._written(addon, (source, held), (target, current), taken_or_matching(taken, held, current) if keep_changes else current)
            )

        return tuple(self.read(addon, source).bind(partial(onto, target=target)) for target in targets if target != source)

    def _written(self, addon: Addon, source: tuple[bpy.types.Scene, EffectValues], target: tuple[bpy.types.Scene, EffectValues], taken: EffectValues, /) -> Outcome[EffectCopy]:
        (origin, held), (scene, current) = source, target
        rows, own = self.editor.stacks.rows, current.effects
        following = {
            name: value if name not in own else merged(taken.effects.get(name, own[name]), value, own[name]) for name, value in held.effects.items() if name in own or name not in taken.effects
        }
        arranged = tuple(filter(following.__contains__, own)) == tuple(filter(following.__contains__, taken.effects))
        recipe = following if arranged else {name: following[name] for name in dict.fromkeys((*own, *following)) if name in following}
        dropped = tuple(name for name, value in own.items() if name not in held.effects and value == taken.effects.get(name))
        stack = self._followed_stack(taken.stack, held.stack, current.stack)
        look = held.look if current.look == taken.look else current.look
        rewritten = any(value != own.get(name) for name, value in recipe.items()) or tuple(filter(own.__contains__, recipe)) != tuple(filter(recipe.__contains__, own))

        def effected(locks: Mapping[Name, frozenset[str]]) -> Outcome[None]:
            return applied(rows, addon, scene, recipe, locks=locks) if rewritten else Ok(None)

        changed = rewritten or bool(dropped) or stack != current.stack or look != current.look
        return (
            ENTRY_LOCKS
            .read(addon, scene)
            .bind(lambda locks: effected(locks.held))
            .bind(lambda _: accumulated(rows.removed(addon, scene, name) for name in dropped))
            .bind(lambda _: Ok(None) if stack is None or stack == current.stack else self._stacked(addon, origin, scene, current.stack, stack))
            .bind(lambda _: Ok(None) if look is None or look == current.look else self._picked(addon, scene, look))
            .bind(lambda _: self.stored(addon).write(scene, held))
            .map(
                lambda _: EffectCopy(
                    changed=changed,
                    kept=(*(name for name, value in recipe.items() if value != held.effects[name]), *((TITLE,) if stack is not None and held.stack is not None and stack != held.stack else ())),
                )
            )
        )

    # --- [STACKS]

    @staticmethod
    def _followed_stack(taken: Valued[LayerStack] | None, source: Valued[LayerStack] | None, own: Valued[LayerStack] | None, /) -> Valued[LayerStack] | None:
        match source, own:
            case Valued() as held, Valued() as kept:
                return merged(kept if taken is None else taken, held, kept)
            case Valued(), None:
                return source if taken is None else None
            case _:
                return own if own is None or own != taken else Valued(LayerStack())

    def _stacked(self, addon: Addon, source: bpy.types.Scene, scene: bpy.types.Scene, own: Valued[LayerStack] | None, stack: Valued[LayerStack], /) -> Outcome[None]:
        """Gives a scene its own copy of the source's stack where the layers differ, then writes every value."""

        def layered(service: LayerStackService) -> Outcome[bpy.types.SceneCompositorEffect]:
            prior = service.head(scene).map(lambda pair: (pair[1],)).default_value(())
            if own is not None and stack.structure == own.structure:
                return service.head(scene).map(lambda pair: pair[0])
            if not stack.structure.layers:
                return service.head(scene).bind(lambda pair: service.reconciled(scene, pair[1], bpy.context, record=Some(stack.structure)).map(lambda _: pair[0]))
            return service.head(source).bind(lambda pair: service.switched(scene, pair[1], bpy.context)).bind(lambda _: remove_ids(prior)).bind(lambda _: service.head(scene)).map(lambda pair: pair[0])

        def valued(entry: bpy.types.SceneCompositorEffect) -> Outcome[None]:
            return combined(stack.captured.map(partial(restored, addon, entry)).default_value(Ok(False)), Enabled.write(entry, stack.enables)).map(lambda *_: None)

        with bpy.context.temp_override(scene=scene):
            return self.editor.stacks.bound(addon).bind(layered).bind(valued)

    def _picked(self, addon: Addon, scene: bpy.types.Scene, look: tuple[str, int], /) -> Outcome[None]:
        """Shows the look a stack came from without applying its preset over the stack."""
        guard = self.editor.picking_guard
        with ExitStack() as scope:
            scope.callback(guard.reset, guard.set(True))
            return self.editor.looking.read(addon, scene).bind(lambda pick: write(pick, {"look": look[0], "strength": look[1]})).map(lambda _: None)


# --- [OPERATIONS] -----------------------------------------------------------------------


def followed[K: Hashable, V](taken: Mapping[K, V], source: Mapping[K, V], own: Mapping[K, V], /) -> dict[K, V]:
    """Joins two later states of one mapping: keys `own` still holds as taken go as they are in `source`, and every other stays."""
    return {key: held[key] for key in dict.fromkeys((*source, *own)) for held in (source if (key in own) == (key in taken) and (key not in own or own[key] == taken[key]) else own,) if key in held}


def merged[T](taken: Valued[T], source: Valued[T], own: Valued[T], /) -> Valued[T]:
    """Joins two later states of one effect input by input, a curve or ramp whole."""
    states = (taken, source, own)
    branches = followed(*(branched(state) for state in states))
    enables = followed(*({flag: flag in state.enables for flag in Enabled} for state in states))
    return Valued(
        source.structure if own.structure == taken.structure else own.structure,
        values=regrouped(snapshot({}), dict(chain.from_iterable(branches.values()))),
        enables=frozenset(flag for flag, enabled in enables.items() if enabled),
    )


def branched(state: Valued[object], /) -> dict[str, tuple[tuple[str, Node[Value, str, str]], ...]]:
    """Groups captured values by the input they belong to."""
    return grouped((prefixes(path)[0], (path, node)) for path, node in state.captured.map(lambda values: values.tree.rows).default_value(()) if path)


def taken_or_matching(taken: Option[EffectValues], source: EffectValues, own: EffectValues, /) -> EffectValues:
    """Returns the effects a scene last took. One that never took any counts those it shares with the source as taken, so a first copy brings them all and removes none."""
    return taken.default_with(
        lambda: msgspec.structs.replace(own, effects={name: value for name, value in own.effects.items() if name in source.effects}, stack=None if source.stack is None else own.stack)
    )


def visible(addon: Addon, entry: bpy.types.SceneCompositorEffect, values: Snapshot, /) -> Outcome[Snapshot]:
    """Leaves out the entering image and the inputs a scene writes itself."""

    def filtered(keys: KeyedTree) -> Snapshot:
        shown = frozenset(key for key, socket in input_sockets(keys).items() if key != COLOR_INPUT.key and not socket.hide_in_modifier)
        return regrouped(values, {path: node for path, node in values.tree.rows if not shown.isdisjoint(prefixes(path)[:1])})

    return KeyedTree.used_by(entry, addon.manifest.id).map(filtered)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EffectCopy", "EffectValues", "SharedEffects"]
