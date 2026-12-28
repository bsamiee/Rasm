"""Layer stacks of a scene: added, edited, copied, switched and removed, every value and keyframe staying with its layer, effect or mask."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import cache, partial
from types import GenericAlias
from typing import final, override, Self

import bpy
from expression import Ok, option
import msgspec

from rasm.compositing.effects.catalog import EffectCatalog, SceneEffects
from rasm.compositing.effects.declaration import CompositorRecord, Entry
from rasm.compositing.effects.entries import group_context, PlacedEffect, tagged
from rasm.compositing.effects.graphs import CameraFrame
from rasm.compositing.stacks.graph import stack_group
from rasm.compositing.stacks.layers import Adjustment, LayerStack, NodeSource, OWNERSHIP, RenderPass, StackLayer, StackPlace, TITLE
from rasm.compositing.stacks.recombination import LightGroups, Recombined
from rasm.compositing.stacks.values import filled, structure, values
from rasm.datablocks.animation.curves import copy_animation
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import bpy_type
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.nodes.settings.contents import EditorSettings
from rasm.nodes.trees.editing import group_tree, new_group, new_node, set_group_tree
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason, typed
from rasm.records.fields import Identifier
from rasm.records.transactions import commit, remove_on_exit, unwrap
from rasm.render.compositor_effects import add_effect, drop_lost_curves, Enabled, move_effect, remove_effect
from rasm.render.files.nodes import output_ports, OutputPorts, render_layers
from rasm.render.view_layers.passes import enable_passes, PassFlags, PassRequest

# --- [TYPES] ----------------------------------------------------------------------------


@final
class LayerEffect[R: CompositorRecord = CompositorRecord](PlacedEffect[R], frozen=True, kw_only=True):
    """An effect in a layer, whose controls sit among the inputs of the stack."""

    stack: "PlacedStack[bpy.types.SceneCompositorEffect | bpy.types.CompositorNodeGroup]"

    @override
    def structure(self) -> Outcome[Entry[R]]:
        return self.stack.structure().map(lambda held: msgspec.structs.replace(held.effects[self.key][1], enables=None))

    @override
    def enabled(self) -> Outcome[frozenset[Enabled]]:
        running = KeyedTree.used_by(self.owner, self.namespace).bind(lambda keys: keys.value(self.owner, self.key))
        return running.map(lambda held: frozenset(Enabled) if held else frozenset())

    @override
    def enable(self, enables: frozenset[Enabled] | None, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        return Ok(False) if enables is None else self.stack.enter({self.key: bool(enables)}, scope=scope)

    @override
    def frame(self) -> Outcome[Mapping[Identifier, Value]]:
        return Ok({})

    @override
    def at(self, scene: bpy.types.Scene, /) -> Self:
        stack = self.stack.at(scene)
        return msgspec.structs.replace(self, scene=scene, stack=stack, owner=stack.owner)

    @override
    def rebuild(self, structure: Entry[R] | None = None, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        def edited(held: LayerStack, entry: Entry[R]) -> LayerStack:
            layer, before = held.effects[self.key]
            wanted = msgspec.structs.replace(entry, enables=before.enables, key=self.key)
            return held.changed(layer.key, lambda found: msgspec.structs.replace(found, _effects=tuple(wanted if other.key == self.key else other for other in found.effects)))

        return self.stack.rebuild(scope=scope) if structure is None else self.stack.structure().bind(lambda held: self.stack.rebuild(edited(held, structure), scope=scope))


@final
class PlacedStack[O: bpy.types.SceneCompositorEffect | bpy.types.CompositorNodeGroup = bpy.types.SceneCompositorEffect](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """A layer stack in use, with what holds its input values: a scene effect, or the group node of a layer in another stack."""

    effects: SceneEffects
    owner: O
    files: bool = True

    @property
    def namespace(self) -> str:
        """Name the stack's group is tagged under."""
        return self.effects.namespace

    @property
    def scene(self) -> bpy.types.Scene:
        """Scene that runs the stack."""
        return self.effects.scene

    @property
    def tree(self) -> Outcome[bpy.types.NodeTree]:
        """Node group of the stack."""
        return KeyedTree.used_by(self.owner, self.namespace).map(lambda keys: keys.tree)

    def nested(self) -> "Outcome[tuple[PlacedStack[bpy.types.CompositorNodeGroup], ...]]":
        """Returns the stacks that layers of this one take as their source."""

        def held(tree: bpy.types.NodeTree) -> tuple[PlacedStack[bpy.types.CompositorNodeGroup], ...]:
            nodes = (node for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeGroup))
            return tuple(PlacedStack(effects=self.effects, owner=node, files=self.files) for node in nodes if group_tree(node).bind(partial(OWNERSHIP.tag, self.namespace)).is_some())

        return self.tree.map(held)

    @staticmethod
    def stored(namespace: str, catalog: EffectCatalog, /) -> RecordProperty[LayerStack]:
        """Structure of a stack on its group."""
        return RecordProperty.of(namespace, OWNERSHIP.key, msgspec.msgpack.Decoder(GenericAlias(LayerStack, (catalog.form,))))

    def at(self, scene: bpy.types.Scene, /) -> Self:
        """Returns the same stack in an evaluated copy of its scene, and a nested one as it is."""
        owner = scene.compositor_effects[self.owner.name] if isinstance(self.owner, bpy.types.SceneCompositorEffect) else self.owner
        return msgspec.structs.replace(self, effects=msgspec.structs.replace(self.effects, scene=scene), owner=owner)

    # --- [VALUES]

    def structure(self) -> Outcome[LayerStack]:
        """Reads the layers, effects and masks of the stack, every control at its default. A layer goes by the name of its panel, which an artist can edit."""
        codec = self.stored(self.namespace, self.effects.catalog)

        def named(held: LayerStack, panels: Mapping[str, bpy.types.NodeTreeInterfacePanel]) -> LayerStack:
            return LayerStack(tuple(msgspec.structs.replace(layer, name=panels[layer.key].name) if layer.key in panels else layer for layer in held.layers))

        return combined(self.tree.bind(codec.read).map(lambda found: found.default_value(LayerStack())), self.panels()).map(named)

    def panels(self) -> Outcome[dict[str, bpy.types.NodeTreeInterfacePanel]]:
        """Returns the interface panel of each layer by key, which has its name and holds its controls."""

        def held(tree: bpy.types.NodeTree) -> dict[str, bpy.types.NodeTreeInterfacePanel]:
            keys = {native: key for (side, key), native in KeyedTree.of(tree, self.namespace).stored.items() if side == "PANEL"}
            items = () if tree.interface is None else tree.interface.root_panel.interface_items
            return {keys[item.identifier]: item for item in items if isinstance(item, bpy.types.NodeTreeInterfacePanel) and item.identifier in keys}

        return self.tree.map(held)

    def read(self) -> Outcome[LayerStack]:
        """Reads the stack as the artist left it, with every value of each layer, effect and mask."""
        return self.structure().bind(lambda held: self.inputs(held).bind(lambda found: filled(held, found, self.effects.catalog)))

    def inputs(self, stack: LayerStack, /) -> Outcome[Mapping[Identifier, Value | EditorSettings]]:
        """Reads the value of every input these layers have, by key."""
        return combined(values(stack, self.effects.catalog), KeyedTree.used_by(self.owner, self.namespace)).bind(
            lambda stated, keys: accumulated(keys.value(self.owner, key).map(lambda value, key=key: (key, value)) for key in stated).map(dict[Identifier, Value | EditorSettings])
        )

    def enter(self, held: Mapping[Identifier, Value | bpy.types.ID | EditorSettings], /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Writes input values by key, answering whether one changed. A fault puts every one back, as does the scope when it closes."""
        return KeyedTree.used_by(self.owner, self.namespace).bind(lambda keys: keys.write(self.owner, held, scope=scope))

    # --- [EFFECTS]

    def entries(self) -> Outcome[tuple[LayerEffect, ...]]:
        """Returns the effects of every layer in the order they run."""
        return self.structure().bind(
            lambda held: accumulated(
                self.effects.catalog.find(type(entry.record)).map(lambda effect, key=key: LayerEffect(effect=effect, scene=self.scene, owner=self.owner, namespace=self.namespace, key=key, stack=self))
                for key, (_, entry) in held.effects.items()
            )
        )

    def effect(self, key: str, /) -> Outcome[LayerEffect]:
        """Returns the effect of a key."""
        return self.entries().bind(
            lambda held: option.of_optional(next((effect for effect in held if effect.key == key), None)).to_result_with(partial(Fault.of, Reason.ABSENT, self.owner, member=key))
        )

    # --- [EDITS]

    def change(self, edit: Callable[[LayerStack], Outcome[LayerStack]], /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Edits the stack as it is now, answering whether anything changed."""
        return self.read().bind(edit).bind(lambda stack: self.write(stack, scope=scope))

    def write(self, stack: LayerStack, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Gives the stack these layers with every value they state.

        A layer, effect or mask that keeps its key keeps its keyframes and the nodes an artist put beside it. One that goes takes
        its keyframes along, unless a scope can still bring it back.

        Returns:
            Whether anything changed. A fault leaves the stack as it was.
        """

        def revised(held: LayerStack, before: Mapping[Identifier, Value | EditorSettings], wanted: LayerStack, stated: Mapping[Identifier, Value | EditorSettings]) -> Outcome[bool]:
            with ExitStack() as rollback:
                rollback.callback(lambda: unwrap(self.enter(before)))
                changed = (
                    (Ok(False) if wanted == held else self.rebuild(wanted, scope=rollback))
                    .bind(lambda rebuilt: self.enter(stated, scope=rollback).map(lambda entered: rebuilt or entered))
                    .bind(lambda wrote: self.refresh().map(lambda derived: wrote or derived))
                )
                return commit(changed, rollback, scope).bind(settled)

        def settled(wrote: bool) -> Outcome[bool]:  # ruff: ignore[boolean-annotated-positional-parameter]
            lost = drop_lost_curves(self.scene, self.owner) if scope is None and isinstance(self.owner, bpy.types.SceneCompositorEffect) else Ok(None)
            return combined(lost, self.effects.settle(scope=scope)).map(lambda _, held: wrote or held)

        catalog = self.effects.catalog
        held = self.structure().bind(lambda found: self.inputs(found).map(lambda before: (found, before)))
        return combined(self._synced(stack), held).bind(
            lambda synced, prior: combined(structure(synced, catalog), values(synced, catalog)).bind(lambda wanted, stated: revised(prior[0], prior[1], wanted, stated))
        )

    def rebuild(self, stack: LayerStack | None = None, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Builds the group again from the structure it stores, or from another, keeping every input value and every node an artist added."""
        codec = self.stored(self.namespace, self.effects.catalog)

        def built(tree: bpy.types.NodeTree, held: LayerStack, rollback: ExitStack) -> Outcome[bool]:
            wanted = held if stack is None else stack
            rollback.callback(lambda: unwrap(codec.write(tree, held)))
            return (
                combined(sources(self.scene, wanted, tree, self.namespace), group_context(self.scene, self.namespace), self._required(wanted, rollback))
                .bind(lambda offered, context, _: stack_group(wanted, self.effects.catalog, context, offered, tree.session_uid, files=self.files, scope=rollback))
                .bind(lambda group: reconcile_tree(group, tree, self.namespace, scope=rollback))
                .bind(lambda changed: codec.write(tree, wanted).map(lambda _: changed or wanted != held))
            )

        with ExitStack() as rollback:
            return commit(combined(self.tree, self.structure()).bind(lambda tree, held: built(tree, held, rollback)), rollback, scope)

    def _synced(self, stack: LayerStack, /) -> Outcome[LayerStack]:
        """Brings the light groups of each recombined layer up to date with its view layer."""

        def synced(layer: StackLayer) -> Outcome[StackLayer]:
            match layer.source:
                case Recombined(layer=name, recombination=LightGroups() as groups) as source:
                    found = option.of_optional(self.scene.view_layers.get(name)).to_result_with(partial(Fault.of, Reason.ABSENT, self.scene.view_layers, member=name))

                    def registered(view_layer: bpy.types.ViewLayer) -> Outcome[StackLayer]:
                        with bpy.context.temp_override(scene=self.scene, view_layer=view_layer):
                            return call_operator(bpy.ops.scene.view_layer_add_used_lightgroups, {}).map(
                                lambda _: msgspec.structs.replace(layer, source=msgspec.structs.replace(source, recombination=groups.synced(tuple(view_layer.lightgroups.keys()))))
                            )

                    return found.bind(registered)
                case _:
                    return Ok(layer)

        return accumulated(map(synced, stack.layers)).map(LayerStack)

    def _required(self, stack: LayerStack, rollback: ExitStack, /) -> Outcome[None]:
        """Turns on the passes the sources read."""

        def requested(layer: StackLayer) -> tuple[PassRequest, ...]:
            match layer.source:
                case RenderPass(layer=name):
                    return (PassRequest(layer=name),)
                case Recombined() as source:
                    return (source.requested(PassFlags.of()),)
                case Adjustment() | NodeSource():
                    return ()

        return enable_passes(self.scene, (request for layer in stack.layers for request in requested(layer)), scope=rollback)

    def refresh(self, evaluated: bpy.types.Scene | None = None, /) -> Outcome[bool]:
        """Writes the hidden inputs the scene decides, for the frame and every effect, answering whether one changed."""
        source = self.scene if evaluated is None else evaluated
        frame = CameraFrame.of(source, self.namespace).bind(lambda held: self.enter(held.values))
        effects = self.entries().bind(lambda held: accumulated(effect.refresh(evaluated) for effect in held))
        nested = self.nested().bind(lambda held: accumulated(stack.refresh(evaluated) for stack in held))
        return combined(frame, effects, nested).map(lambda framed, wrote, inside: framed or any(wrote) or any(inside))

    # --- [COPIES]

    def duplicate(self, place: StackPlace, /, *, scope: ExitStack | None = None) -> Outcome[StackPlace]:
        """Adds a copy after a layer, an effect or a mask, with its values, keyframes, drivers, source node and effect groups.

        Returns:
            Place of the copy. Nodes an artist linked between two steps of the original stay with it alone.
        """

        def copied(stack: LayerStack, pairs: Mapping[StackPlace, StackPlace], tree: bpy.types.NodeTree) -> Outcome[StackPlace]:
            leads = {lead(origin): lead(made) for origin, made in pairs.items() if place.mask is not None or origin.mask is None}

            def animated(keys: KeyedTree) -> Outcome[None]:
                moved = ((key, new + key.removeprefix(old)) for key in keys.sockets.inputs for old, new in leads.items() if key == old or key.startswith(f"{old}_"))
                return accumulated(combined(keys.bound(self.owner, key), keys.bound(self.owner, other)).bind(copy_animation) for key, other in moved).map(lambda _: None)

            with ExitStack() as rollback:
                made = (
                    accumulated(
                        copy_node(tree, tree, f"{origin.layer}_source", f"{new.layer}_source", self.namespace, scope=rollback) for origin, new in pairs.items() if origin == StackPlace(origin.layer)
                    )
                    .bind(lambda _: self.write(stack, scope=rollback))
                    .bind(lambda _: accumulated(copy_group(tree, old, new, self.namespace, scope=rollback) for old, new in leads.items()))
                    .bind(lambda _: KeyedTree.used_by(self.owner, self.namespace).bind(animated))
                )
                return commit(made.map(lambda _: pairs[place]), rollback, scope)

        return combined(self.read().bind(lambda held: held.duplicated(place)), self.tree).bind(lambda found, tree: copied(*found, tree))


@final
class SceneStacks(msgspec.Struct, frozen=True, dict=True):
    """Layer stacks of a scene, each run by a scene effect of its own ahead of the other effects."""

    effects: SceneEffects

    def entries(self) -> tuple[PlacedStack, ...]:
        """Returns every stack in the order the scene lists them."""
        held = tagged(self.effects.scene, self.effects.namespace).items()
        return tuple(PlacedStack(effects=self.effects, owner=owner) for owner, tag in held if tag.key == OWNERSHIP.key)

    def find(self, name: str | None = None, /) -> Outcome[PlacedStack]:
        """Returns the stack of a name, or without one the first that runs, else the first there is."""
        held = self.entries()
        found = next((stack for stack in held if stack.owner.name == name), None) if name is not None else next((stack for stack in held if Enabled.read(stack.owner)), next(iter(held), None))
        return option.of_optional(found).to_result_with(partial(Fault.of, Reason.ABSENT, self.effects.scene.compositor_effects, member=TITLE if name is None else name))

    def add(self, stack: LayerStack | None = None, /, *, name: str = TITLE, files: bool = True, scope: ExitStack | None = None) -> Outcome[PlacedStack]:
        """Adds a stack that runs in place of the others, and writes its layers to a file with each frame unless `files` is off."""

        def placed(tree: bpy.types.NodeTree, rollback: ExitStack) -> Outcome[PlacedStack]:
            running = self.find().map(lambda held: Enabled.read(held.owner)).default_value(frozenset(Enabled))
            codec = PlacedStack.stored(self.effects.namespace, self.effects.catalog)
            made = codec.write(tree, LayerStack()).bind(lambda _: add_effect(self.effects.scene, tree, name=name, index=0, enables=frozenset(), scope=rollback))
            return (
                made
                .map(lambda owner: PlacedStack(effects=self.effects, owner=owner, files=files))
                .bind(lambda held: held.rebuild(scope=rollback).bind(lambda _: held.write(LayerStack() if stack is None else stack, scope=rollback)).map(lambda _: held))
                .bind(lambda held: self._run(held, running, rollback).map(lambda _: held))
            )

        with ExitStack() as rollback:
            made = OWNERSHIP.acquire(self.effects.namespace, partial(new_group, bpy.types.CompositorNodeTree, name), source=self.effects.scene, scope=rollback)
            return commit(made.bind(lambda tree: placed(tree, rollback)), rollback, scope)

    def write(self, stack: LayerStack, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Gives these layers to the stack that runs, or to a new one where the scene has none, answering whether anything changed."""
        return self.find().map(lambda held: held.write(stack, scope=scope)).default_with(lambda _: self.add(stack, scope=scope).map(lambda _: True))

    def switch(self, name: str, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Runs a stack in place of the one that runs now, answering whether another one did."""

        def switched(held: PlacedStack, running: PlacedStack) -> Outcome[bool]:
            if held == running:
                return Ok(False)
            with ExitStack() as rollback:
                return commit(self._run(held, Enabled.read(running.owner) or frozenset(Enabled), rollback).map(lambda _: True), rollback, scope)

        return combined(self.find(name), self.find()).bind(switched)

    def _run(self, held: PlacedStack, enables: frozenset[Enabled], rollback: ExitStack, /) -> Outcome[None]:
        def flagged(stack: PlacedStack) -> Outcome[bool]:
            before = Enabled.read(stack.owner)
            rollback.callback(lambda: unwrap(Enabled.write(stack.owner, before)))
            return Enabled.write(stack.owner, enables if stack.owner == held.owner else frozenset())

        effects = self.effects.scene.compositor_effects
        rollback.callback(move_effect, self.effects.scene, held.owner, effects.find(held.owner.name))
        return accumulated(map(flagged, self.entries())).bind(lambda _: move_effect(self.effects.scene, held.owner, 0)).bind(lambda _: write(effects, {"active": held.owner})).map(lambda _: None)

    def duplicate(self, name: str, /, *, scope: ExitStack | None = None) -> Outcome[PlacedStack]:
        """Adds a copy of a stack, with its values, keyframes and every node in it, that runs in place of it."""

        def copied(held: PlacedStack, tree: bpy.types.NodeTree, rollback: ExitStack) -> Outcome[PlacedStack]:
            def placed(copy: bpy.types.NodeTree) -> Outcome[PlacedStack]:
                made = add_effect(self.effects.scene, copy, name=held.owner.name, index=0, enables=frozenset(), scope=rollback).map(lambda owner: PlacedStack(effects=self.effects, owner=owner))
                return made.bind(
                    lambda stack: (
                        held
                        .structure()
                        .bind(held.inputs)
                        .bind(lambda found: stack.enter(found, scope=rollback))
                        .bind(lambda _: copy_animation(held.owner, stack.owner))
                        .bind(lambda _: stack.rebuild(scope=rollback))
                        .bind(lambda _: stack.refresh())
                        .bind(lambda _: self._run(stack, Enabled.read(held.owner) or frozenset(Enabled), rollback))
                        .map(lambda _: stack)
                    )
                )

            return typed(bpy.types.CompositorNodeTree, tree, tree.copy()).bind(lambda copy: OWNERSHIP.adopt(self.effects.namespace, copy, source=self.effects.scene, scope=rollback)).bind(placed)

        with ExitStack() as rollback:
            return commit(self.find(name).bind(lambda held: held.tree.bind(lambda tree: copied(held, tree, rollback))), rollback, scope)

    def remove(self, name: str, /) -> Outcome[None]:
        """Removes a stack with its keyframes, and its group unless another stack holds it. The next one runs in its place."""

        def removed(held: PlacedStack, tree: bpy.types.NodeTree) -> Outcome[None]:
            running = Enabled.read(held.owner)

            def next_one() -> Outcome[None]:
                rest = next(iter(self.entries()), None)
                if rest is None or not running:
                    return Ok(None)
                with ExitStack() as rollback:
                    return commit(self._run(rest, running, rollback), rollback)

            return (
                remove_effect(self.effects.scene, held.owner)
                .bind(lambda _: remove_ids((tree,) if tree.users == int(tree.use_fake_user) else ()))
                .bind(lambda _: next_one())
                .bind(lambda _: self.effects.settle())
                .map(lambda _: None)
            )

        return self.find(name).bind(lambda held: held.tree.bind(partial(removed, held)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def sources(scene: bpy.types.Scene, record: LayerStack, tree: bpy.types.NodeTree, namespace: str, /) -> Outcome[dict[Identifier, OutputPorts]]:
    """Reads matching Render Layers and owned node outputs before planning a stack."""
    live = KeyedTree.of(tree, namespace).nodes
    requested = (source.layer for layer in record.layers if isinstance((source := layer.source), RenderPass | Recombined))

    def observed(passes: dict[str, OutputPorts]) -> Outcome[dict[Identifier, OutputPorts]]:
        with ExitStack() as scope, bpy.context.temp_override(scene=scene):

            @cache
            def temporary() -> Outcome[bpy.types.CompositorNodeTree]:
                return remove_on_exit(scope, bpy.data.node_groups.remove, new_group(bpy.types.CompositorNodeTree, tree.name))

            @cache
            def defaults(kind: type[bpy.types.Node]) -> Outcome[OutputPorts]:
                return temporary().bind(lambda group: new_node(group, kind)).map(output_ports)

            def outputs(layer: StackLayer) -> Outcome[OutputPorts]:
                match layer.source, live.get(layer.node):
                    case RenderPass(layer=name) | Recombined(layer=name), _:
                        return Ok(passes[name])
                    case NodeSource(node=identifier), node if node is not None and node.bl_idname == identifier:
                        return Ok(output_ports(node))
                    case NodeSource(node=identifier), _:
                        return bpy_type(bpy.types.Node, identifier).bind(defaults)
                    case Adjustment(), _:
                        return Ok({})

            return accumulated(outputs(layer).map(lambda found: (layer.node, found)) for layer in record.layers).map(dict[Identifier, OutputPorts])

    return render_layers(scene, requested, lambda _layer, node: Ok(output_ports(node)), live.values()).bind(observed)


def lead(place: StackPlace, /) -> Identifier:
    """Returns the key that leads every input of a layer, an effect or a mask."""
    holder = place.layer if place.effect is None else place.effect
    return holder if place.mask is None else f"{holder}_blend_masks_{place.mask}"


def copy_node(source: bpy.types.NodeTree, target: bpy.types.NodeTree, old: Identifier, new: Identifier, namespace: str, /, *, scope: ExitStack) -> Outcome[bool]:
    """Copies an owned node with its settings into a tree under another key, answering whether the source has one."""
    held = KeyedTree.of(source, namespace).nodes.get(old)
    if held is None:
        return Ok(False)

    def filled(made: bpy.types.Node, settings: Snapshot) -> Outcome[bool]:
        return settings.apply(made).outcome.bind(lambda _: OwnershipTag(key=new).write(namespace, made)).map(lambda _: True)

    return Snapshot.capture(held).bind(lambda settings: remove_on_exit(scope, target.nodes.remove, new_node(target, type(held))).bind(lambda made: filled(made, settings)))


def copy_group(tree: bpy.types.NodeTree, old: Identifier, new: Identifier, namespace: str, /, *, scope: ExitStack) -> Outcome[bool]:
    """Gives a group node a copy of another one's group, with what an artist added in it, answering whether both are there."""
    nodes = KeyedTree.of(tree, namespace).nodes
    held = option.of_optional(nodes.get(old)).bind(group_tree).to_optional()
    if held is None or new not in nodes:
        return Ok(False)
    before = group_tree(nodes[new]).to_optional()
    copy = remove_on_exit(scope, bpy.data.node_groups.remove, typed(bpy.types.CompositorNodeTree, held, held.copy()))
    if before is not None:
        scope.callback(set_group_tree, nodes[new], before)
    return copy.bind(lambda made: set_group_tree(nodes[new], made)).map(lambda _: True)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PlacedStack", "SceneStacks"]
