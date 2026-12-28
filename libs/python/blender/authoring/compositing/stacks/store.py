"""Layer stacks of a scene: added, edited, copied, switched and removed, every value and keyframe staying with its layer, effect or mask."""

from collections.abc import Callable, Collection, Mapping
from contextlib import ExitStack
from functools import cache, partial
from types import GenericAlias
from typing import final, override, Self

import bpy
from expression import Ok, option
import msgspec

from rasm.compositing.effects.catalog import duplicate_effect, EffectCatalog, SceneEffects
from rasm.compositing.effects.declaration import CompositorRecord, Entry
from rasm.compositing.effects.entries import Placed, PlacedEffect, tagged
from rasm.compositing.effects.graphs import CameraFrame, GroupContext
from rasm.compositing.stacks.graph import stack_group
from rasm.compositing.stacks.layers import Adjustment, filled, LayerStack, NodeSource, OWNERSHIP, RenderPass, StackLayer, StackPlace, structure, TITLE, values
from rasm.compositing.stacks.recombination import LightGroups, Recombined
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.ownership import Ownership, OwnershipTag
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import bpy_type
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.nodes.groups.definitions import NodeGroup
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.settings.contents import EditorSettings
from rasm.nodes.trees.editing import group_tree, new_group, new_node, set_group_tree
from rasm.nodes.trees.keys import KeyedTree
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason, typed
from rasm.records.fields import Identifier
from rasm.records.transactions import commit, remove_on_exit
from rasm.render.compositor_effects import add_effect, Enabled, move_effect, remove_effect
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
            return held.replaced(StackPlace(layer.key, self.key), msgspec.structs.replace(entry, enables=before.enables, key=self.key))

        return self.stack.rebuild(scope=scope) if structure is None else self.stack.structure().bind(lambda held: self.stack.rebuild(edited(held, structure), scope=scope))


@final
class PlacedStack[O: bpy.types.SceneCompositorEffect | bpy.types.CompositorNodeGroup = bpy.types.SceneCompositorEffect](Placed[LayerStack, O], frozen=True, kw_only=True):
    """A layer stack in use. Its values sit on a scene effect, or on the group node of a layer in another stack."""

    catalog: EffectCatalog
    files: bool = True

    @property
    def effects(self) -> SceneEffects:
        """Effects of the scene that runs the stack."""
        return SceneEffects(self.scene, self.catalog, self.namespace)

    # --- [KIND]

    @property
    @override
    def ownership(self) -> Ownership[bpy.types.CompositorNodeTree]:
        return OWNERSHIP

    @property
    @override
    def codec(self) -> RecordProperty[LayerStack]:
        return RecordProperty.of(self.namespace, OWNERSHIP.key, msgspec.msgpack.Decoder(GenericAlias(LayerStack, (self.catalog.form,))))

    @override
    def definition(self, structure: LayerStack, context: GroupContext, tree: bpy.types.NodeTree, /, *, scope: ExitStack | None = None) -> Outcome[NodeGroup]:
        def requested(layer: StackLayer) -> tuple[PassRequest, ...]:
            match layer.source:
                case RenderPass(layer=name):
                    return (PassRequest(layer=name),)
                case Recombined() as source:
                    return (source.requested(PassFlags.of()),)
                case Adjustment() | NodeSource():
                    return ()

        passes = enable_passes(self.scene, (request for layer in structure.layers for request in requested(layer)), scope=scope)
        return combined(sources(self.scene, structure, tree, self.namespace), passes).bind(
            lambda offered, _: stack_group(structure, self.catalog, context, offered, tree.session_uid, files=self.files, scope=scope)
        )

    @override
    def _shown(self, structure: LayerStack, /) -> Outcome[Collection[Identifier]]:
        return values(structure, self.catalog).map(lambda held: held.keys())

    @override
    def _filled(self, structure: LayerStack, values: Mapping[Identifier, Value | EditorSettings], /) -> Outcome[LayerStack]:
        return filled(structure, values, self.catalog)

    @override
    def _planned(self, wanted: LayerStack, _prior: LayerStack, /) -> Outcome[tuple[LayerStack, Mapping[Identifier, Value | EditorSettings]]]:
        return self._synced(wanted).bind(lambda synced: combined(structure(synced, self.catalog), values(synced, self.catalog)).map(lambda shape, stated: (shape, stated)))

    @override
    def _shared(self, tree: bpy.types.NodeTree, /) -> bool:
        beside = any(other.node_group == tree for other in self.scene.compositor_effects if other != self.owner)
        home = OWNERSHIP.tag(self.namespace, tree).filter(lambda tag: tag.source == self.scene).is_some()
        elsewhere = (other for scene in bpy.data.scenes if scene != self.scene and not scene.is_runtime_data for other in scene.compositor_effects)
        return beside or (not home and any(other.node_group == tree for other in elsewhere))

    @override
    def write(self, wanted: LayerStack, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Gives the stack these layers with every value they state, and the scene the settings its effects need, answering whether anything changed."""
        return super().write(wanted, scope=scope).bind(lambda wrote: self.effects.settle(scope=scope).map(lambda held: wrote or held))

    @override
    def isolate(self, *, scope: ExitStack | None = None) -> Outcome[bpy.types.NodeTree]:
        """Returns the group after giving the stack one of its own where another scene shares it. A layer shows another stack through that stack's own group."""
        return super().isolate(scope=scope) if isinstance(self.owner, bpy.types.SceneCompositorEffect) else self.group

    # --- [LAYERS]

    @override
    def structure(self) -> Outcome[LayerStack]:
        """Reads the layers, effects and masks of the stack, every control at its default. A layer goes by the name of its panel, which an artist can edit."""

        def named(held: LayerStack, panels: Mapping[str, bpy.types.NodeTreeInterfacePanel]) -> LayerStack:
            return LayerStack(tuple(msgspec.structs.replace(layer, name=panels[layer.key].name) if layer.key in panels else layer for layer in held.layers))

        return combined(self.group.bind(self.codec.read).map(lambda found: found.default_value(LayerStack())), self.panels()).map(named)

    def panels(self) -> Outcome[dict[str, bpy.types.NodeTreeInterfacePanel]]:
        """Returns the interface panel of each layer by key, which has its name and holds its controls."""

        def held(tree: bpy.types.NodeTree) -> dict[str, bpy.types.NodeTreeInterfacePanel]:
            keys = {item.identifier: key for (side, key), item in KeyedTree.of(tree, self.namespace).resolved.items() if side == "PANEL"}
            items = tree.interface.root_panel.interface_items
            return {keys[item.identifier]: item for item in items if isinstance(item, bpy.types.NodeTreeInterfacePanel) and item.identifier in keys}

        return self.group.map(held)

    def nested(self) -> "Outcome[tuple[PlacedStack[bpy.types.CompositorNodeGroup], ...]]":
        """Returns the stacks that layers of this one take as their source."""

        def held(tree: bpy.types.NodeTree) -> tuple[PlacedStack[bpy.types.CompositorNodeGroup], ...]:
            nodes = (node for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeGroup))
            shown = (node for node in nodes if group_tree(node).bind(partial(OWNERSHIP.tag, self.namespace)).is_some())
            return tuple(PlacedStack(scene=self.scene, owner=node, namespace=self.namespace, catalog=self.catalog, files=self.files) for node in shown)

        return self.group.map(held)

    def entries(self) -> Outcome[tuple[LayerEffect, ...]]:
        """Returns the effects of every layer in the order they run."""
        whole: PlacedStack[bpy.types.SceneCompositorEffect | bpy.types.CompositorNodeGroup] = PlacedStack(
            scene=self.scene, owner=self.owner, namespace=self.namespace, catalog=self.catalog, files=self.files
        )

        def placed(entry: Entry) -> Outcome[LayerEffect]:
            return self.catalog.find(type(entry.record)).map(
                lambda effect: LayerEffect(effect=effect, scene=self.scene, owner=self.owner, namespace=self.namespace, key=entry.key, stack=whole)
            )

        return self.structure().bind(lambda held: accumulated(placed(entry) for _, entry in held.effects.values()))

    def effect(self, key: str, /) -> Outcome[LayerEffect]:
        """Returns the effect of a key."""
        return self.entries().bind(
            lambda held: option.of_optional(next((effect for effect in held if effect.key == key), None)).to_result_with(partial(Fault.of, Reason.ABSENT, self.owner, member=key))
        )

    def change(self, edit: Callable[[LayerStack], Outcome[LayerStack]], /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Edits the stack as it is now, answering whether anything changed."""
        return self.read().bind(edit).bind(lambda stack: self.write(stack, scope=scope))

    def duplicate(
        self, place: StackPlace, /, *, source: "PlacedStack[bpy.types.SceneCompositorEffect] | None" = None, onto: StackPlace | None = None, scope: ExitStack | None = None
    ) -> Outcome[StackPlace]:
        """Adds a copy of a layer, an effect or a mask, with its values, keyframes, drivers, source node and effect groups.

        Args:
            place: What is copied.
            source: Stack that holds it, in this scene or another, this one while `None`.
            onto: Layer the copy of a layer comes after, layer that takes an effect, or layer or effect whose blend takes a mask. While `None` it comes
                right after the original, and a layer of another stack on top.
            scope: Scope that takes the copy back when it closes.

        Returns:
            Place of the copy. Nodes an artist linked between two steps of the original stay with it alone.
        """

        def copied[P: bpy.types.SceneCompositorEffect | bpy.types.CompositorNodeGroup](
            origin: PlacedStack[P], stack: LayerStack, pairs: Mapping[StackPlace, StackPlace], tree: bpy.types.NodeTree, theirs: bpy.types.NodeTree
        ) -> Outcome[StackPlace]:
            leads = {old.lead: new.lead for old, new in pairs.items() if place.mask is not None or old.mask is None}
            layers = tuple((old, new) for old, new in pairs.items() if old == StackPlace(old.layer))
            with ExitStack() as rollback:
                made = (
                    accumulated(copy_node(theirs, tree, *(item_key(held.layer, StackLayer.source) for held in pair), self.namespace, scope=rollback) for pair in layers)
                    .bind(lambda _: self.write(stack, scope=rollback))
                    .bind(lambda _: accumulated(copy_group(theirs, tree, old, new, self.namespace, scope=rollback) for old, new in leads.items()))
                    .bind(lambda _: self.copy_keyframes(origin, leads))
                )
                return commit(made.map(lambda _: pairs[place]), rollback, scope)

        if source is None:
            return combined(self.read().bind(lambda held: held.copied(place, onto=onto)), self.group).bind(lambda found, tree: copied(self, *found, tree, tree))
        planned = combined(self.read(), source.read()).bind(lambda held, theirs: held.copied(place, source=theirs, onto=onto))
        return combined(planned, self.group, source.group).bind(lambda found, tree, theirs: copied(source, *found, tree, theirs))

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

        return accumulated(map(synced, stack.layers)).map(lambda layers: msgspec.structs.replace(stack, _layers=layers))

    # --- [SCENE]

    def at(self, scene: bpy.types.Scene, /) -> Self:
        """Returns the same stack in an evaluated copy of its scene, and a nested one as it is."""
        return msgspec.structs.replace(self, scene=scene, owner=scene.compositor_effects[self.owner.name] if isinstance(self.owner, bpy.types.SceneCompositorEffect) else self.owner)

    @override
    def refresh(self, evaluated: bpy.types.Scene | None = None, /) -> Outcome[bool]:
        """Writes the hidden inputs the scene decides, for the frame and every effect, answering whether one changed."""
        frame = CameraFrame.of(self.scene if evaluated is None else evaluated, self.namespace).bind(lambda held: self.enter(held.values))
        effects = self.entries().bind(lambda held: accumulated(effect.refresh(evaluated) for effect in held))
        nested = self.nested().bind(lambda held: accumulated(stack.refresh(evaluated) for stack in held))
        return combined(frame, effects, nested).map(lambda framed, wrote, inside: framed or any(wrote) or any(inside))


@final
class SceneStacks(msgspec.Struct, frozen=True, dict=True):
    """Layer stacks of a scene, each run by a scene effect of its own ahead of the other effects."""

    effects: SceneEffects

    def entries(self) -> tuple[PlacedStack, ...]:
        """Returns every stack in the order the scene lists them."""
        return tuple(self._held(owner) for owner, tag in tagged(self.effects.scene, self.effects.namespace).items() if tag.key == OWNERSHIP.key)

    def _held(self, owner: bpy.types.SceneCompositorEffect, /, *, files: bool = True) -> PlacedStack:
        return PlacedStack(scene=self.effects.scene, owner=owner, namespace=self.effects.namespace, catalog=self.effects.catalog, files=files)

    def find(self, name: str | None = None, /) -> Outcome[PlacedStack]:
        """Returns the stack of a name, or without one the first that runs, else the first there is."""
        held = self.entries()
        found = next((stack for stack in held if stack.owner.name == name), None) if name is not None else next((stack for stack in held if Enabled.read(stack.owner)), next(iter(held), None))
        return option.of_optional(found).to_result_with(partial(Fault.of, Reason.ABSENT, self.effects.scene.compositor_effects, member=TITLE if name is None else name))

    def add(self, stack: LayerStack | None = None, /, *, name: str = TITLE, files: bool = True, scope: ExitStack | None = None) -> Outcome[PlacedStack]:
        """Adds a stack that runs in place of the others, and writes its layers to a file with each frame unless `files` is off."""

        def placed(tree: bpy.types.NodeTree, rollback: ExitStack) -> Outcome[PlacedStack]:
            running = self.find().map(lambda held: Enabled.read(held.owner)).default_value(frozenset(Enabled))
            made = add_effect(self.effects.scene, tree, name=name, index=0, enables=frozenset(), scope=rollback).map(lambda owner: self._held(owner, files=files))
            return made.bind(
                lambda held: (
                    held
                    .rebuild(scope=rollback)
                    .bind(lambda _: held.write(LayerStack() if stack is None else stack, scope=rollback))
                    .bind(lambda _: self._run(held, running, rollback))
                    .map(lambda _: held)
                )
            )

        with ExitStack() as rollback:
            made = OWNERSHIP.acquire(self.effects.namespace, partial(new_group, bpy.types.CompositorNodeTree, name), source=self.effects.scene, scope=rollback)
            return commit(made.bind(lambda tree: placed(tree, rollback)), rollback, scope)

    def write(self, stack: LayerStack, /, *, enables: frozenset[Enabled] | None = None, files: bool = True, scope: ExitStack | None = None) -> Outcome[bool]:
        """Gives these layers to the stack that runs, or to a new one where the scene has none, answering whether anything changed.

        The stack runs in the evaluations given, or in those it did. `files` is whether a new one writes its layers to a file.

        Returns:
            Whether anything changed, or a fault that leaves the scene as it was.
        """
        with ExitStack() as rollback:
            wrote = self.find().map(lambda held: held.write(stack, scope=rollback)).default_with(lambda _: self.add(stack, files=files, scope=rollback).map(lambda _: True))
            flagged = wrote if enables is None else combined(wrote, wrote.bind(lambda _: self.find())).bind(lambda changed, held: Enabled.write(held.owner, enables, scope=rollback).map(lambda ran: changed or ran))
            return commit(flagged, rollback, scope)

    def switch(self, name: str, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Runs a stack in place of the one that runs now, answering whether another one did."""

        def switched(held: PlacedStack, running: PlacedStack) -> Outcome[bool]:
            if held == running:
                return Ok(False)
            with ExitStack() as rollback:
                return commit(self._run(held, Enabled.read(running.owner) or frozenset(Enabled), rollback).map(lambda _: True), rollback, scope)

        return combined(self.find(name), self.find()).bind(switched)

    def _run(self, held: PlacedStack, enables: frozenset[Enabled], rollback: ExitStack, /) -> Outcome[None]:
        effects = self.effects.scene.compositor_effects
        rollback.callback(move_effect, self.effects.scene, held.owner, effects.find(held.owner.name))
        flagged = (Enabled.write(stack.owner, enables if stack.owner == held.owner else frozenset(), scope=rollback) for stack in self.entries())
        return accumulated(flagged).bind(lambda _: move_effect(self.effects.scene, held.owner, 0)).bind(lambda _: write(effects, {"active": held.owner})).map(lambda _: None)

    def duplicate(self, name: str, /, *, scope: ExitStack | None = None) -> Outcome[PlacedStack]:
        """Adds a copy of a stack, with its values, keyframes and every node in it, that runs in place of it."""

        def copied(held: PlacedStack, rollback: ExitStack) -> Outcome[PlacedStack]:
            made = duplicate_effect(self.effects.scene, held.owner, scope=rollback).map(self._held)
            return made.bind(lambda copy: copy.rebuild(scope=rollback).bind(lambda _: self._run(copy, Enabled.read(held.owner) or frozenset(Enabled), rollback)).map(lambda _: copy))

        with ExitStack() as rollback:
            return commit(self.find(name).bind(lambda held: copied(held, rollback)), rollback, scope)

    def repair(self) -> Outcome[bool]:
        """Gives each stack a group of its own again where a copy of its scene shares one, and shows it in the layers that take the stack as their source."""

        def separated(held: PlacedStack) -> Outcome[tuple[bpy.types.NodeTree, bpy.types.NodeTree]]:
            return held.group.bind(lambda before: held.isolate().bind(lambda after: (Ok(False) if before == after else held.rebuild()).map(lambda _: (before, after))))

        def shown(pairs: tuple[tuple[bpy.types.NodeTree, bpy.types.NodeTree], ...]) -> Outcome[bool]:
            moved = {before: after for before, after in pairs if before != after}
            inner = accumulated(held.nested() for held in self.entries()) if moved else Ok(())
            nodes = inner.map(lambda found: tuple((stack.owner, tree) for held in found for stack in held for tree in stack.group.to_option().to_list() if tree in moved))
            return nodes.bind(lambda rows: accumulated(set_group_tree(node, moved[tree]) for node, tree in rows)).map(lambda _: bool(moved))

        return accumulated(map(separated, self.entries())).bind(shown)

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

        return self.find(name).bind(lambda held: held.group.bind(partial(removed, held)))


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


def copy_node(source: bpy.types.NodeTree, target: bpy.types.NodeTree, old: Identifier, new: Identifier, namespace: str, /, *, scope: ExitStack) -> Outcome[bool]:
    """Copies an owned node with its settings into a tree under another key, answering whether the source has one."""
    held = KeyedTree.of(source, namespace).nodes.get(old)
    if held is None:
        return Ok(False)

    def filled(made: bpy.types.Node, settings: Snapshot) -> Outcome[bool]:
        return settings.apply(made).outcome.bind(lambda _: OwnershipTag(key=new).write(namespace, made)).map(lambda _: True)

    return Snapshot.capture(held).bind(lambda settings: remove_on_exit(scope, target.nodes.remove, new_node(target, type(held))).bind(lambda made: filled(made, settings)))


def copy_group(source: bpy.types.NodeTree, target: bpy.types.NodeTree, old: Identifier, new: Identifier, namespace: str, /, *, scope: ExitStack) -> Outcome[bool]:
    """Gives a group node a copy of the group another one has, in its tree or a second one, with what an artist added in it, answering whether both are there."""
    nodes = KeyedTree.of(target, namespace).nodes
    held = option.of_optional(KeyedTree.of(source, namespace).nodes.get(old)).bind(group_tree).to_optional()
    if held is None or new not in nodes:
        return Ok(False)
    before = group_tree(nodes[new]).to_optional()
    copy = remove_on_exit(scope, bpy.data.node_groups.remove, typed(bpy.types.CompositorNodeTree, held, held.copy()))
    if before is not None:
        scope.callback(set_group_tree, nodes[new], before)
    return copy.bind(lambda made: set_group_tree(nodes[new], made)).map(lambda _: True)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PlacedStack", "SceneStacks"]
