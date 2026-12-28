"""Layer stacks of a scene: added, edited, copied, switched and removed, every value and keyframe staying with its layer, effect or mask."""

from collections.abc import Callable, Collection, Mapping
from contextlib import ExitStack, nullcontext
from functools import cache, partial
from types import GenericAlias
from typing import Final, final, override, Self

import bpy
from expression import Ok, option
import msgspec

from rasm.compositing.effects.catalog import duplicate_effect, EffectCatalog, keeping_active, SceneEffects
from rasm.compositing.effects.declaration import CompositorRecord, Entry
from rasm.compositing.effects.entries import Placed, PlacedEffect, tagged
from rasm.compositing.effects.graphs import CameraFrame, GroupContext
from rasm.compositing.stacks.graph import SourceNode, stack_group
from rasm.compositing.stacks.layers import Adjustment, filled, LayerStack, NestedStack, NodeSource, OWNERSHIP, PictureFile, RenderPass, Source, StackLayer, StackPlace, structure, TITLE, values
from rasm.compositing.stacks.recombination import LightGroups, Recombined
from rasm.datablocks.ids.blocks import build_id, copy_id, remove_ids
from rasm.datablocks.ids.ownership import Ownership
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.descriptors import Descriptor, portable
from rasm.datablocks.rna.structs import bpy_type, struct_at
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.image_data.images import load_image
from rasm.image_data.settings import ImageSettings
from rasm.nodes.expressions.values import Expr
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.settings.contents import EditorSettings
from rasm.nodes.trees.editing import group_tree, new_group, new_node, set_group_tree
from rasm.nodes.trees.keys import KeyedTree
from rasm.records.faults import accumulated, combined, converted_value, Outcome, present
from rasm.records.fields import Identifier
from rasm.records.transactions import commit, remove_on_exit
from rasm.render.compositor_effects import add_effect, COLOR_INPUT, Enabled, move_effect, remove_effect
from rasm.render.files.nodes import output_ports, OutputPorts, render_layer, render_layers
from rasm.render.view_layers.passes import enable_passes, PassFlags, PassRequest

# --- [VALUES] ---------------------------------------------------------------------------

VALUED: Final = (bpy.types.ShaderNodeValue, bpy.types.CompositorNodeRGB, bpy.types.CompositorNodeNormal)
"""Nodes whose output holds the value a person gives them."""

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
                case Adjustment() | NodeSource() | NestedStack():
                    return ()

        passes = enable_passes(self.scene, (request for layer in structure.layers for request in requested(layer)), scope=scope)
        return combined(self._sources(structure, tree, scope), passes).bind(lambda offered, _: stack_group(structure, self.catalog, context, offered, tree.session_uid, files=self.files, scope=scope))

    def _sources(self, record: LayerStack, tree: bpy.types.NodeTree, scope: ExitStack | None, /) -> Outcome[dict[Identifier, SourceNode]]:
        """Returns the source node of each layer with the outputs its settings give it. One an artist changed since the record keeps the change, and has the outputs of that."""
        live = KeyedTree.of(tree, self.namespace).nodes
        requested = (layer.source.layer for layer in record.layers if isinstance(layer.source, RenderPass | Recombined))

        def observed(prior: LayerStack, passes: dict[str, OutputPorts]) -> Outcome[dict[Identifier, SourceNode]]:
            before = {layer.node: layer.source for layer in prior.layers}
            with ExitStack() as scratch, bpy.context.temp_override(scene=self.scene):

                @cache
                def trial() -> Outcome[bpy.types.CompositorNodeTree]:
                    return remove_on_exit(scratch, bpy.data.node_groups.remove, new_group(bpy.types.CompositorNodeTree, tree.name))

                def tried(node: Expr) -> Outcome[SourceNode]:
                    made = trial().bind(lambda group: new_node(group, node.kind))
                    return made.bind(lambda fresh: write(fresh, node.members).map(lambda _: (node, output_ports(fresh))))

                def owned(layer: StackLayer, kind: type[bpy.types.Node]) -> Outcome[SourceNode]:
                    held = live.get(layer.node)
                    kept = held if isinstance(held, kind) and before.get(layer.node) == layer.source else None
                    members = source_members(self, layer.source, kept, scope)
                    return members.map(lambda found: Expr(kind=kind, members=found, key=layer.node)).bind(lambda node: tried(node) if kept is None else Ok((node, output_ports(kept))))

                def source(layer: StackLayer) -> Outcome[SourceNode]:
                    match layer.source:
                        case RenderPass(layer=name) | Recombined(layer=name):
                            return Ok((render_layer(self.scene, name).keyed(layer.node), passes[name]))
                        case NodeSource(node=identifier):
                            return bpy_type(bpy.types.Node, identifier).bind(partial(owned, layer))
                        case NestedStack():
                            return owned(layer, bpy.types.CompositorNodeGroup)
                        case Adjustment():
                            return Ok((group_input(COLOR_INPUT), {}))

                return accumulated(source(layer).map(lambda found, key=layer.node: (key, found)) for layer in record.layers).map(dict[Identifier, SourceNode])

        offered = render_layers(self.scene, requested, lambda _layer, node: Ok(output_ports(node)), live.values())
        return combined(self.codec.read(tree).map(lambda found: found.default_value(LayerStack())), offered).bind(observed)

    @override
    def _shown(self, structure: LayerStack, /) -> Outcome[Collection[Identifier]]:
        return values(structure, self.catalog).map(lambda held: held.keys())

    @override
    def _filled(self, structure: LayerStack, values: Mapping[Identifier, Value | EditorSettings], /) -> Outcome[LayerStack]:
        return filled(structure, values, self.catalog).bind(self._sourced)

    def _sourced(self, stack: LayerStack, /) -> Outcome[LayerStack]:
        """Reads what each layer shows from its node, whose settings an artist edits there."""

        def read(nodes: Mapping[Identifier, bpy.types.Node], nested: Mapping[bpy.types.Node, PlacedStack[bpy.types.CompositorNodeGroup]], layer: StackLayer) -> Outcome[StackLayer]:
            node = nodes.get(layer.node)
            match layer.source:
                case NodeSource(node=identifier) as source if node is not None and node.bl_idname == identifier:
                    found: Outcome[Source] = node_settings(source, node)
                case NestedStack(name=name) if node is not None and node in nested:
                    shown = next((held.owner.name for held in SceneStacks(self.effects).entries() if held.owner.node_group == nested[node].owner.node_tree), name)
                    found = nested[node].read().map(lambda held: NestedStack(name=shown, stack=held))
                case source:
                    found = Ok(source)
            return found.map(lambda source: msgspec.structs.replace(layer, source=source))

        nodes = self.group.map(lambda tree: KeyedTree.of(tree, self.namespace).nodes)
        return combined(nodes, self.nested()).bind(
            lambda live, nested: accumulated(read(live, {held.owner: held for held in nested}, layer) for layer in stack.layers).map(lambda layers: msgspec.structs.replace(stack, _layers=layers))
        )

    @override
    def _entered(self, wanted: LayerStack, stated: Mapping[Identifier, Value | EditorSettings], scope: ExitStack, /) -> Outcome[bool]:
        """Enters the values of the stack, and those of each nested one on the node that shows it."""

        def inside(nodes: Mapping[Identifier, bpy.types.Node], nested: tuple[PlacedStack[bpy.types.CompositorNodeGroup], ...]) -> Outcome[bool]:
            shown = {nodes.get(layer.node): layer.source.stack for layer in wanted.layers if isinstance(layer.source, NestedStack)}
            rows = ((held, shown[held.owner]) for held in nested if held.owner in shown)
            return accumulated(held.write(stack, scope=scope) for held, stack in rows).map(any)

        nodes = self.group.map(lambda tree: KeyedTree.of(tree, self.namespace).nodes)
        return combined(self.enter(stated, scope=scope), combined(nodes, self.nested()).bind(inside)).map(lambda *changes: any(changes))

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
        entered = super().write
        with ExitStack() as rollback:
            ready = self._nesting(wanted, rollback)
            inner = None if scope is None else rollback.enter_context(ExitStack())
            wrote = commit(ready.bind(lambda held: entered(held, scope=inner)), rollback, scope)
        return wrote.bind(lambda changed: self.effects.settle(scope=scope).map(lambda held: changed or held))

    def _nesting(self, stack: LayerStack, rollback: ExitStack, /) -> Outcome[LayerStack]:
        """Finds the stack each nested one names, or adds one with its layers where that has others."""
        stacks = SceneStacks(self.effects)

        def shape(held: LayerStack) -> Outcome[LayerStack]:
            return structure(held, self.catalog)

        def found(layer: StackLayer) -> Outcome[StackLayer]:
            source = layer.source
            if not isinstance(source, NestedStack):
                return Ok(layer)
            there = next((held for held in stacks.entries() if held.owner.name == source.name and held.owner != self.owner), None)
            alike = Ok(False) if there is None else combined(there.read().bind(shape), shape(source.stack)).map(lambda *shapes: shapes[0] == shapes[1])
            added = partial(stacks.add, source.stack, name=source.name, files=self.files, run=False, scope=rollback)
            name = alike.bind(lambda same: Ok(source.name) if same else added().map(lambda held: held.owner.name))
            return name.map(lambda held: msgspec.structs.replace(layer, source=msgspec.structs.replace(source, name=held)))

        return accumulated(map(found, stack.layers)).map(lambda layers: msgspec.structs.replace(stack, _layers=layers))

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
            return self.catalog.find(type(entry.record)).map(lambda effect: LayerEffect(effect=effect, scene=self.scene, owner=self.owner, namespace=self.namespace, key=entry.key, stack=whole))

        return self.structure().bind(lambda held: accumulated(placed(entry) for _, entry in held.effects.values()))

    def effect(self, key: str, /) -> Outcome[LayerEffect]:
        """Returns the effect of a key."""
        return self.entries().bind(lambda held: present(self.owner, key, next((effect for effect in held if effect.key == key), None)))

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

        def copied(plan: tuple[LayerStack, Mapping[StackPlace, StackPlace]], tree: bpy.types.NodeTree, theirs: bpy.types.NodeTree) -> Outcome[StackPlace]:
            stack, pairs = plan
            leads = {old.lead: new.lead for old, new in pairs.items() if place.mask is not None or old.mask is None}
            with ExitStack() as rollback:
                made = (
                    self
                    .write(stack, scope=rollback)
                    .bind(lambda _: accumulated(copy_group(theirs, tree, old, new, self.namespace, scope=rollback) for old, new in leads.items()))
                    .bind(lambda _: self.rebuild(scope=rollback))
                    .bind(lambda _: self.copy_keyframes(self, leads) if source is None else self.copy_keyframes(source, leads))
                )
                return commit(made.map(lambda _: pairs[place]), rollback, scope)

        theirs: Outcome[LayerStack | None] = Ok(None) if source is None else source.read()
        planned = combined(self.read(), theirs).bind(lambda held, other: held.copied(place, source=other, onto=onto))
        return combined(planned, self.group, self.group if source is None else source.group).bind(copied)

    def _synced(self, stack: LayerStack, /) -> Outcome[LayerStack]:
        """Brings the light groups of each recombined layer up to date with its view layer."""

        def synced(layer: StackLayer) -> Outcome[StackLayer]:
            match layer.source:
                case Recombined(layer=name, recombination=LightGroups() as groups) as source:
                    found = present(self.scene.view_layers, name, self.scene.view_layers.get(name))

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
        return present(self.effects.scene.compositor_effects, TITLE if name is None else name, found)

    def add(self, stack: LayerStack | None = None, /, *, name: str = TITLE, files: bool = True, run: bool = True, scope: ExitStack | None = None) -> Outcome[PlacedStack]:
        """Adds a stack that runs in place of the others, or stands by unless `run`, and writes its layers to a file with each frame unless `files` is off."""

        def placed(tree: bpy.types.NodeTree, rollback: ExitStack) -> Outcome[PlacedStack]:
            running = self.find().map(lambda held: Enabled.read(held.owner)).default_value(frozenset(Enabled))
            made = add_effect(self.effects.scene, tree, name=name, index=0, enables=frozenset(), scope=rollback).map(lambda owner: self._held(owner, files=files))
            return made.bind(
                lambda held: (
                    held
                    .rebuild(scope=rollback)
                    .bind(lambda _: held.write(LayerStack() if stack is None else stack, scope=rollback))
                    .bind(lambda _: self._run(held, running, rollback) if run else Ok(None))
                    .map(lambda _: held)
                )
            )

        with nullcontext() if run else keeping_active(self.effects.scene), ExitStack() as rollback:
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
            flagged = (
                wrote
                if enables is None
                else combined(wrote, wrote.bind(lambda _: self.find())).bind(lambda changed, held: Enabled.write(held.owner, enables, scope=rollback).map(lambda ran: changed or ran))
            )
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
            return made.bind(
                lambda copy: (
                    copy
                    .rebuild(scope=rollback)
                    .bind(lambda _: copy.change(lambda stack: Ok(stack.duplicated()), scope=rollback))
                    .bind(lambda _: self._run(copy, Enabled.read(held.owner) or frozenset(Enabled), rollback))
                    .map(lambda _: copy)
                )
            )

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


def source_members(stack: PlacedStack, source: Source, node: bpy.types.Node | None, scope: ExitStack | None, /) -> Outcome[dict[str, Value]]:
    """Returns what a source states of its node, the data-blocks it names found or loaded, or those the node has."""
    match source:
        case NodeSource(picture=PictureFile() as picture):
            shown = None if node is None else struct_at(node, "image", bpy.types.Image).to_optional()
            return (load_image(picture.path, picture.settings, scope=scope) if shown is None else Ok(shown)).map(lambda image: {"image": IdName.of(image), **source.settings, **dict(source.colors)})
        case NodeSource():
            return Ok({**source.settings, **dict(source.colors)})
        case NestedStack(name=name):
            shown = None if node is None else group_tree(node).to_optional()
            return (SceneStacks(stack.effects).find(name).bind(lambda held: held.group) if shown is None else Ok(shown)).map(lambda tree: {"node_tree": IdName.of(tree)})
        case _:
            return Ok({})


def node_settings(source: NodeSource, node: bpy.types.Node, /) -> Outcome[NodeSource]:
    """Reads the settings of a source node, the values it takes in no link, and the file of its image where Blender reads that from one."""
    image = struct_at(node, "image", bpy.types.Image).filter(
        lambda held: held.source in {"FILE", "SEQUENCE", "MOVIE", "TILED"} and bool(held.filepath) and held.packed_file is None and held.library is None
    )
    picture = image.map(
        lambda held: PictureFile(
            path=held.filepath, settings=ImageSettings(colorspace=held.colorspace_settings.name or None, alpha_mode=held.alpha_mode, source="SEQUENCE" if held.source == "SEQUENCE" else None)
        )
    ).to_optional()
    common, sides = bpy.types.Node.bl_rna.properties, ("inputs", "outputs") if isinstance(node, VALUED) else ("inputs",)
    own = Descriptor.saved(node, lambda prop: prop.identifier not in common and (picture is None or prop.identifier != "image"))
    sockets = {f"{side}[{index}].default_value": socket for side in sides for index, socket in enumerate(getattr(node, side)) if socket.enabled and not socket.is_linked}
    values = {
        path: portable(value)
        for path, socket in sockets.items()
        for held in Descriptor.resolve(socket, "default_value", bpy.types.Property).to_option().to_list()
        for value in held.restorable(socket).to_list()
    }
    colored = frozenset(path for path in values if isinstance(sockets[path], bpy.types.NodeSocketColor))
    colors = accumulated(converted_value(tuple[float, float, float, float], node, values[path]).map(lambda color, path=path: (path, color)) for path in values if path in colored)
    return combined(Snapshot.capture(node, own), colors).map(
        lambda members, held: msgspec.structs.replace(source, settings={**members.values, **{path: value for path, value in values.items() if path not in colored}}, colors=held, picture=picture)
    )


def copy_group(source: bpy.types.NodeTree, target: bpy.types.NodeTree, old: Identifier, new: Identifier, namespace: str, /, *, scope: ExitStack) -> Outcome[bool]:
    """Gives a group node a copy of the group another one has, in its tree or a second one, with what an artist added in it, answering whether both are there."""
    nodes = KeyedTree.of(target, namespace).nodes
    held = option.of_optional(KeyedTree.of(source, namespace).nodes.get(old)).bind(group_tree).to_optional()
    if held is None or new not in nodes:
        return Ok(False)
    before = group_tree(nodes[new]).to_optional()
    copy = build_id(copy_id(held), Ok, scope)
    if before is not None:
        scope.callback(set_group_tree, nodes[new], before)
    return copy.bind(lambda made: set_group_tree(nodes[new], made)).map(lambda _: True)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PlacedStack", "SceneStacks"]
