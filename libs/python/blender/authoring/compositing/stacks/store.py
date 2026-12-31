"""Layer stacks of a scene: added, edited, copied, switched and removed, every value and keyframe staying with its layer, effect or mask."""

from collections.abc import Callable, Collection, Iterator, Mapping
from contextlib import ExitStack, nullcontext
from functools import cache, partial
import re
from types import GenericAlias
from typing import Final, final, override, Self

import bpy
from expression import Ok
import msgspec

from rasm.compositing.effects.catalog import duplicate_effect, EffectCatalog, keeping_active, SceneEffects
from rasm.compositing.effects.declaration import CompositorRecord, Entry
from rasm.compositing.effects.entries import Placed, PlacedEffect, tagged
from rasm.compositing.effects.graphs import CameraFrame, GroupContext
from rasm.compositing.stacks.graph import SourceNode, stack_group
from rasm.compositing.stacks.layers import Adjustment, LayerStack, NestedStack, NodeSource, OWNERSHIP, PictureFile, RenderPass, Source, StackLayer, StackPlace, stored, TITLE
from rasm.compositing.stacks.recombination import LightGroups, Recombined
from rasm.datablocks.animation import copy_animation
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.ownership import Ownership
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import bpy_type, struct_at
from rasm.datablocks.rna.values import snapshot_value, Value
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.image_data.images import load_image
from rasm.image_data.settings import ImageSettings
from rasm.nodes.expressions.values import Expr
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.settings.contents import EditorSettings
from rasm.nodes.trees.editing import copy_tree, group_tree, new_group, new_node, set_group_tree
from rasm.nodes.trees.keys import KeyedTree
from rasm.records.faults import accumulated, combined, completed, converted_value, keyed, Outcome, present
from rasm.records.fields import Identifier
from rasm.records.transactions import commit, remove_on_exit
from rasm.render.compositor_effects import add_effect, COLOR_INPUT, Enabled, move_effect, remove_effect
from rasm.render.files.nodes import output_ports, OutputPorts, render_layer, render_layers
from rasm.render.view_layers.passes import add_used_lightgroups, enable_passes, PassFlags, PassRequest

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
        running = self.keys.bind(lambda keys: keys.value(self.owner, self.key))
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

    @override
    def write(self, wanted: LayerStack, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Gives the stack these layers with every value they state, and the scene the settings its effects need, answering whether anything changed."""
        entered = super().write
        with ExitStack() as rollback:
            ready = self._nesting(wanted, rollback).bind(partial(self._synced, rollback))
            wrote = ready.bind(lambda held: entered(held, scope=rollback))
            settled = wrote.bind(lambda changed: self.effects.settle(scope=rollback).map(lambda held: changed or held))
            return commit(settled, rollback, scope).bind(lambda changed: self.pruned(scope=scope).map(lambda _: changed))

    @override
    def isolate(self, *, scope: ExitStack | None = None) -> Outcome[bpy.types.NodeTree]:
        """Returns the group after giving the stack one of its own where another scene shares it. A layer shows another stack through that stack's own group."""
        return super().isolate(scope=scope) if isinstance(self.owner, bpy.types.SceneCompositorEffect) else self.group

    def _sources(self, record: LayerStack, tree: bpy.types.NodeTree, scope: ExitStack | None, /) -> Outcome[dict[Identifier, SourceNode]]:
        """Returns the source node of each layer with the outputs its settings give it. One an artist changed since the record keeps the change, and has the outputs of that."""
        live = KeyedTree.of(tree, self.namespace).nodes
        requested = (layer.source.layer for layer in record.layers if isinstance(layer.source, RenderPass | Recombined))

        def observed(prior: LayerStack, passes: dict[str, OutputPorts]) -> Outcome[dict[Identifier, SourceNode]]:
            before = {layer.node: layer.source for layer in prior.layers}
            with bpy.context.temp_override(scene=self.scene), ExitStack() as scratch:

                @cache
                def trial() -> Outcome[bpy.types.CompositorNodeTree]:
                    return remove_on_exit(scratch, bpy.data.node_groups.remove, new_group(bpy.types.CompositorNodeTree, tree.name))

                def tried(node: Expr) -> Outcome[SourceNode]:
                    made = trial().bind(lambda group: new_node(group, node.kind))
                    return made.bind(lambda fresh: write(fresh, node.members).map(lambda _: (node, output_ports(fresh))))

                def owned(layer: StackLayer, kind: type[bpy.types.Node]) -> Outcome[SourceNode]:
                    held = live.get(layer.node)
                    kept = held if isinstance(held, kind) and before.get(layer.node) == layer.source else None
                    members = source_members(self.effects, layer.source, kept, scope)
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

                return keyed((layer.node, source(layer)) for layer in record.layers)

        offered = render_layers(self.scene, requested, lambda _layer, node: Ok(output_ports(node)), live.values())
        return combined(self.codec.read(tree).map(lambda found: found.default_value(LayerStack())), offered).bind(observed)

    @override
    def _shown(self, structure: LayerStack, /) -> Outcome[Collection[Identifier]]:
        return structure.values(self.catalog).map(lambda held: held.keys())

    @override
    def _filled(self, structure: LayerStack, values: Mapping[Identifier, Value | EditorSettings], /) -> Outcome[LayerStack]:
        return structure.filled(values, self.catalog).bind(self._sourced)

    def _sourced(self, stack: LayerStack, /) -> Outcome[LayerStack]:
        """Reads what each layer shows from its node, whose settings an artist edits there."""

        def read(nodes: Mapping[Identifier, bpy.types.Node], nested: Mapping[bpy.types.CompositorNodeGroup, PlacedStack[bpy.types.CompositorNodeGroup]], layer: StackLayer) -> Outcome[StackLayer]:
            node = nodes.get(layer.node)
            match layer.source:
                case NodeSource(node=identifier) as source if node is not None and node.bl_idname == identifier:
                    found: Outcome[Source] = node_settings(source, node, self.scene)
                case NestedStack(name=name) if isinstance(node, bpy.types.CompositorNodeGroup) and node in nested:
                    shown = next((held.owner.name for held in SceneStacks(self.effects).entries() if held.owner.node_group == nested[node].owner.node_tree), name)
                    found = nested[node].read().map(lambda held: NestedStack(name=shown, stack=held))
                case source:
                    found = Ok(source)
            return found.map(lambda source: msgspec.structs.replace(layer, source=source))

        return combined(self.keys, self.nested()).bind(lambda keys, nested: stack.traversed(partial(read, keys.nodes, {held.owner: held for held in nested})))

    @override
    def _applied(self, wanted: LayerStack, scope: ExitStack, /) -> Outcome[bool]:
        """Enters the values of the stack, and those of each nested one on the node that shows it."""

        def inside(keys: KeyedTree, nested: tuple[PlacedStack[bpy.types.CompositorNodeGroup], ...]) -> Outcome[bool]:
            shown = {keys.nodes.get(layer.node): layer.source.stack for layer in wanted.layers if isinstance(layer.source, NestedStack)}
            return accumulated(held.write(shown[held.owner], scope=scope) for held in nested if held.owner in shown).map(any)

        return combined(self.keys, self.nested()).bind(inside)

    @override
    def _planned(self, wanted: LayerStack, _prior: LayerStack, /) -> Outcome[tuple[LayerStack, Mapping[Identifier, Value | EditorSettings]]]:
        return combined(wanted.structure(self.catalog), wanted.values(self.catalog)).outcome

    @override
    def _shared(self, tree: bpy.types.NodeTree, /) -> bool:
        beside = any(other.node_group == tree for other in self.scene.compositor_effects if other != self.owner)
        home = OWNERSHIP.tag(self.namespace, tree).filter(lambda tag: tag.source == self.scene).is_some()
        elsewhere = (other for scene in bpy.data.scenes if scene != self.scene and not scene.is_runtime_data for other in scene.compositor_effects)
        return beside or (not home and any(other.node_group == tree for other in elsewhere))

    def _nesting(self, stack: LayerStack, rollback: ExitStack, /) -> Outcome[LayerStack]:
        """Finds the stack each nested one names, or adds one with its layers where that has others.

        One added before is found again under the number Blender gave its name, and by what its source nodes hold where a stated one leaves settings to Blender.

        Returns:
            The stack with the name of each one it shows, or the faults of one that could not be read or added.
        """
        stacks, stem = SceneStacks(self.effects), partial(re.compile(r"\.\d+$").sub, "")

        def shape(held: LayerStack, sourced: Callable[[NodeSource], Outcome[NodeSource]] = Ok) -> Outcome[object]:
            """What the group of a stack holds: its layers with every input at its default, and the values of a stack nested in it, as those lie on a node of the group."""
            return self._synced(rollback, held, sourced).bind(lambda synced: synced.structure(self.catalog, inner=False)).map(partial(stored, keyed=True))

        def found(layer: StackLayer) -> Outcome[StackLayer]:
            source = layer.source
            if not isinstance(source, NestedStack):
                return Ok(layer)
            named = sorted((held for held in stacks.entries() if held.owner != self.owner and stem(held.owner.name) == stem(source.name)), key=lambda held: held.owner.name != source.name)
            there = tuple((held, plan) for held in named for plan in held.read().bind(shape).to_option().to_list())

            def alike(wanted: object) -> PlacedStack | None:
                return next((held for held, plan in there if plan == wanted), None)

            stated = shape(source.stack).map(alike)
            settled = stated.bind(lambda held: Ok(held) if held is not None or not there else shape(source.stack, partial(settled_source, self.effects)).map(alike))
            shown = settled.bind(lambda held: stacks.add(source.stack, name=source.name, files=self.files, run=False, scope=rollback) if held is None else Ok(held))
            return shown.map(lambda held: msgspec.structs.replace(layer, source=msgspec.structs.replace(source, name=held.owner.name)))

        return stack.traversed(found)

    def _synced(self, scope: ExitStack, stack: LayerStack, sourced: Callable[[NodeSource], Outcome[NodeSource]] = Ok, /) -> Outcome[LayerStack]:
        """Brings the light groups of each recombined layer up to date with its view layer, those of nested stacks as well, and each source node by `sourced`. The scope takes back the groups a view layer got."""

        def synced(layer: StackLayer) -> Outcome[StackLayer]:
            match layer.source:
                case Recombined(layer=name, recombination=LightGroups() as groups) as source:
                    found = present(self.scene.view_layers, name, self.scene.view_layers.get(name))
                    names = found.bind(partial(add_used_lightgroups, self.scene, scope=scope))
                    return names.map(lambda held: msgspec.structs.replace(layer, source=msgspec.structs.replace(source, recombination=groups.synced(held))))
                case NodeSource() as source:
                    return sourced(source).map(lambda held: msgspec.structs.replace(layer, source=held))
                case NestedStack(stack=inner) as source:
                    return self._synced(scope, inner, sourced).map(lambda held: msgspec.structs.replace(layer, source=msgspec.structs.replace(source, stack=held)))
                case _:
                    return Ok(layer)

        return stack.traversed(synced)

    # --- [LAYERS]

    @override
    def structure(self) -> Outcome[LayerStack]:
        """Reads the layers, effects and masks of the stack, every control at its default. A layer goes by the name of its panel, which an artist can edit."""

        def named(held: LayerStack, panels: Mapping[str, bpy.types.NodeTreeInterfacePanel]) -> LayerStack:
            return LayerStack(tuple(msgspec.structs.replace(layer, name=panels[layer.key].name) if layer.key in panels else layer for layer in held.layers))

        return combined(self.group.bind(self.codec.read).map(lambda found: found.default_value(LayerStack())), self.panels()).map(named)

    def panels(self) -> Outcome[dict[str, bpy.types.NodeTreeInterfacePanel]]:
        """Returns the interface panel of each layer by key, which has its name and holds its controls."""

        def held(group: KeyedTree) -> dict[str, bpy.types.NodeTreeInterfacePanel]:
            keys = {item.identifier: key for (side, key), item in group.resolved.items() if side == "PANEL"}
            items = group.tree.interface.root_panel.interface_items
            return {keys[item.identifier]: item for item in items if isinstance(item, bpy.types.NodeTreeInterfacePanel) and item.identifier in keys}

        return self.keys.map(held)

    def nested(self) -> "Outcome[tuple[PlacedStack[bpy.types.CompositorNodeGroup], ...]]":
        """Returns the stacks that layers of this one take as their source."""

        def held(tree: bpy.types.NodeTree) -> tuple[PlacedStack[bpy.types.CompositorNodeGroup], ...]:
            nodes = (node for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeGroup))
            shown = (node for node in nodes if group_tree(node).bind(partial(OWNERSHIP.tag, self.namespace)).is_some())
            return tuple(PlacedStack(scene=self.scene, owner=node, namespace=self.namespace, catalog=self.catalog, files=self.files) for node in shown)

        return self.group.map(held)

    def sources(self) -> Outcome[tuple[bpy.types.Node, ...]]:
        """Returns the nodes that layers of this one state by class and take their picture from."""

        def held(stack: LayerStack, group: KeyedTree) -> tuple[bpy.types.Node, ...]:
            nodes = group.nodes
            return tuple(nodes[layer.node] for layer in stack.layers if isinstance(layer.source, NodeSource) and layer.node in nodes)

        return combined(self.structure(), self.keys).map(held)

    def entries(self) -> Outcome[tuple[LayerEffect, ...]]:
        """Returns the effects of every layer in the order they run."""

        def placed(entry: Entry) -> Outcome[LayerEffect]:
            return self.catalog.find(entry).map(lambda effect: LayerEffect(effect=effect, scene=self.scene, owner=self.owner, namespace=self.namespace, key=entry.key, stack=self))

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

        def copied(stack: LayerStack, pairs: Mapping[StackPlace, StackPlace]) -> Outcome[StackPlace]:
            leads = {old.lead: new.lead for old, new in pairs.items() if place.mask is not None or old.mask is None}
            standing = frozenset(tree for held in SceneStacks(self.effects).entries() for tree in held.group.to_option().to_list())
            with ExitStack() as rollback:
                made = self.write(stack, scope=rollback).bind(lambda _: self._brought(self if source is None else source, leads, standing, rollback))
                return commit(made.map(lambda _: pairs[place]), rollback, scope)

        theirs: Outcome[LayerStack | None] = Ok(None) if source is None else source.read()
        return combined(self.read(), theirs).bind(lambda held, other: held.copied(place, source=other, onto=onto)).bind(lambda plan: copied(*plan))

    def _brought(
        self,
        source: "PlacedStack[bpy.types.SceneCompositorEffect | bpy.types.CompositorNodeGroup]",
        leads: Mapping[Identifier, Identifier],
        standing: frozenset[bpy.types.NodeTree],
        scope: ExitStack,
        /,
    ) -> Outcome[None]:
        """Copies what no record holds of what `leads` names: effect groups with the nodes an artist put in them, and keyframes and drivers of the inputs and source nodes, through each nested stack whose group is not among those `standing` before."""

        def nested(theirs: PlacedStack[bpy.types.CompositorNodeGroup], ours: PlacedStack[bpy.types.CompositorNodeGroup]) -> Outcome[None]:
            whole = theirs.structure().map(lambda held: {place.lead: place.lead for place in held.places() if place.mask is None})
            return combined(whole, ours.group).bind(lambda found, tree: ours.copy_keyframes(theirs, found) if tree in standing else ours._brought(theirs, found, standing, scope))

        def grouped(theirs: KeyedTree, ours: KeyedTree) -> Outcome[bool]:
            pairs = ((theirs.nodes[old], ours.nodes[new]) for old, new in leads.items() if old in theirs.nodes and new in ours.nodes)
            return accumulated(copy_group(node, target, scope) for node, target in pairs).bind(lambda _: self.rebuild(scope=scope))

        def sourced(theirs: KeyedTree, ours: KeyedTree, shown: tuple[PlacedStack[bpy.types.CompositorNodeGroup], ...], made: tuple[PlacedStack[bpy.types.CompositorNodeGroup], ...]) -> Outcome[None]:
            origins, copies = ({held.owner: held for held in stacks} for stacks in (shown, made))
            keys = ((item_key(old, Source), item_key(new, Source)) for old, new in leads.items())
            pairs = ((theirs.nodes[old], ours.nodes[new]) for old, new in keys if old in theirs.nodes and new in ours.nodes)
            return accumulated(
                nested(origin, twin) if (origin := origins.get(old)) is not None and (twin := copies.get(new)) is not None else copy_animation(old, new).map(lambda _: None) for old, new in pairs
            ).map(lambda _: None)

        return (
            combined(source.keys, self.keys)
            .bind(grouped)
            .bind(lambda _: self.copy_keyframes(source, leads))
            .bind(lambda _: combined(source.keys, self.keys, source.nested(), self.nested()).bind(sourced))
        )

    # --- [SCENE]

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

    # --- [READS]

    def entries(self) -> tuple[PlacedStack, ...]:
        """Returns every stack in the order the scene lists them."""
        return tuple(self._held(owner) for owner, tag in tagged(self.effects.scene, self.effects.namespace).items() if tag.key == OWNERSHIP.key)

    def find(self, name: str | None = None, /) -> Outcome[PlacedStack]:
        """Returns the stack of a name, or without one the first that runs, else the first there is."""
        held = self.entries()
        found = next((stack for stack in held if stack.owner.name == name), None) if name is not None else next((stack for stack in held if Enabled.read(stack.owner)), next(iter(held), None))
        return present(self.effects.scene.compositor_effects, TITLE if name is None else name, found)

    def _held(self, owner: bpy.types.SceneCompositorEffect, /, *, files: bool = True) -> PlacedStack:
        return PlacedStack(scene=self.effects.scene, owner=owner, namespace=self.effects.namespace, catalog=self.effects.catalog, files=files)

    # --- [EDITS]

    def add(self, stack: LayerStack | PlacedStack | None = None, /, *, name: str = TITLE, files: bool = True, run: bool = True, scope: ExitStack | None = None) -> Outcome[PlacedStack]:
        """Adds a stack from layers or a copy of a stack in this scene, including its nodes, keyframes and drivers.

        A new stack takes `name`, a copy takes Blender's name for the duplicate. It runs in place of the others unless `run` is off, and writes a layered file per frame unless `files` is off.

        Returns:
            The new stack, or a fault that undoes the addition.
        """
        scene = self.effects.scene

        def placed(owner: bpy.types.SceneCompositorEffect, previous: frozenset[Enabled] = frozenset(Enabled)) -> Outcome[PlacedStack]:
            held = self._held(owner, files=files)

            def edits() -> Iterator[Outcome[bool | None]]:
                yield held.rebuild(scope=rollback)
                if isinstance(stack, PlacedStack):
                    yield held.change(lambda layers: Ok(layers.duplicated()), scope=rollback)
                    if not run:
                        yield Enabled.write(owner, frozenset(), scope=rollback)
                else:
                    yield held.write(LayerStack() if stack is None else stack, scope=rollback)
                if run:
                    running = (Enabled.read(stack.owner) or previous) if isinstance(stack, PlacedStack) else previous
                    yield self._run(held, running, rollback)

            return completed(edits()).map(lambda _: held)

        def fresh(tree: bpy.types.NodeTree) -> Outcome[PlacedStack]:
            running = self.find().map(lambda held: Enabled.read(held.owner)).default_value(frozenset(Enabled))
            return add_effect(scene, tree, name=name, index=0, enables=frozenset(), scope=rollback).bind(partial(placed, previous=running))

        with nullcontext() if run else keeping_active(scene), ExitStack() as rollback:
            if isinstance(stack, PlacedStack):
                source = present(scene.compositor_effects, stack.owner.name, stack.owner if stack.scene == scene and stack.namespace == self.effects.namespace else None)
                made = source.bind(lambda owner: duplicate_effect(scene, owner, scope=rollback)).bind(placed)
            else:
                made = OWNERSHIP.acquire(self.effects.namespace, partial(new_group, bpy.types.CompositorNodeTree, name), source=scene, scope=rollback).bind(fresh)
            return commit(made, rollback, scope)

    def write(self, stack: LayerStack, /, *, enables: frozenset[Enabled] | None = None, files: bool = True, scope: ExitStack | None = None) -> Outcome[bool]:
        """Gives these layers to the stack that runs, or to a new one where the scene has none, answering whether anything changed.

        The stack runs in the evaluations given, or in those it did. `files` is whether a new one writes its layers to a file.

        Returns:
            Whether anything changed, or a fault that leaves the scene as it was.
        """

        def flagged(held: PlacedStack, *, changed: bool) -> Outcome[bool]:
            return Ok(changed) if enables is None else Enabled.write(held.owner, enables, scope=rollback).map(lambda ran: changed or ran)

        with ExitStack() as rollback:
            wrote = self.find().map(lambda held: held.write(stack, scope=rollback).bind(lambda changed: flagged(held, changed=changed)))
            return commit(wrote.default_with(lambda _: self.add(stack, files=files, scope=rollback).bind(partial(flagged, changed=True))), rollback, scope)

    def switch(self, name: str, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Runs a stack in place of the one that runs now, answering whether another one did."""

        def switched(held: PlacedStack, running: PlacedStack) -> Outcome[bool]:
            return Ok(False) if held == running else self._run(held, Enabled.read(running.owner) or frozenset(Enabled), scope).map(lambda _: True)

        return combined(self.find(name), self.find()).bind(switched)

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
                return self._run(rest, running, None) if rest is not None and running else Ok(None)

            return (
                remove_effect(self.effects.scene, held.owner)
                .bind(lambda _: remove_ids((tree,) if tree.users == int(tree.use_fake_user) else ()))
                .bind(lambda _: next_one())
                .bind(lambda _: self.effects.settle())
                .map(lambda _: None)
            )

        return self.find(name).bind(lambda held: held.group.bind(partial(removed, held)))

    def _run(self, held: PlacedStack, enables: frozenset[Enabled], scope: ExitStack | None, /) -> Outcome[None]:
        scene, effects = self.effects.scene, self.effects.scene.compositor_effects
        with ExitStack() as rollback:
            rollback.callback(move_effect, scene, held.owner, effects.find(held.owner.name))
            flagged = accumulated(Enabled.write(stack.owner, enables if stack.owner == held.owner else frozenset(), scope=rollback) for stack in self.entries())
            moved = flagged.bind(lambda _: move_effect(scene, held.owner, 0))
            return commit(moved.bind(lambda _: write(effects, {"active": held.owner}, scope=rollback)).map(lambda _: None), rollback, scope)


# --- [OPERATIONS] -----------------------------------------------------------------------


def source_members(effects: SceneEffects, source: Source, node: bpy.types.Node | None, scope: ExitStack | None, /) -> Outcome[dict[str, Value]]:
    """Returns what a source states of its node, the data-blocks it names found or loaded, or those the node has."""
    match source:
        case NodeSource(picture=picture):
            scene = {"scene": IdName.of(effects.scene)} if source.own_scene else {}
            members: dict[str, Value] = {**source.settings, **scene, **dict(source.colors)}
            if picture is None:
                return Ok(members)
            shown = None if node is None else struct_at(node, "image", bpy.types.Image).to_optional()
            return (load_image(picture.path, picture.settings, scope=scope) if shown is None else Ok(shown)).map(lambda image: {"image": IdName.of(image), **members})
        case NestedStack(name=name):
            shown = None if node is None else group_tree(node).to_optional()
            return (SceneStacks(effects).find(name).bind(lambda held: held.group) if shown is None else Ok(shown)).map(lambda tree: {"node_tree": IdName.of(tree)})
        case _:
            return Ok({})


def node_settings(source: NodeSource, node: bpy.types.Node, scene: bpy.types.Scene, /) -> Outcome[NodeSource]:
    """Reads the settings of a source node, the values it takes in no link, and the file of its image. An image packed, generated or painted on has no such file, and goes by its name among the settings."""
    image = struct_at(node, "image", bpy.types.Image).filter(
        lambda held: bool(held.filepath) and (held.source in {"SEQUENCE", "MOVIE"} or (held.source in {"FILE", "TILED"} and not (held.packed_files or held.is_dirty)))
    )
    picture = image.map(lambda held: PictureFile(path=bpy.path.abspath(held.filepath, library=held.library) if held.library else held.filepath, settings=ImageSettings.of(held))).to_optional()
    common = bpy.types.Node.bl_rna.properties
    own_scene = struct_at(node, "scene", bpy.types.Scene).to_optional() == scene
    own = Descriptor.saved(node, lambda prop: prop.identifier not in common and (picture is None or prop.identifier != "image") and (not own_scene or prop.identifier != "scene"))
    sides = (("inputs", node.inputs), ("outputs", node.outputs)) if isinstance(node, VALUED) else (("inputs", node.inputs),)
    sockets = {f"{side}[{index}].default_value": socket for side, ports in sides if ports is not None for index, socket in enumerate(ports) if socket.enabled and not socket.is_linked}
    live = {
        path: value
        for path, socket in sockets.items()
        for held in Descriptor.resolve(socket, "default_value", bpy.types.Property).to_option().to_list()
        for value in held.restorable(socket).to_list()
        if not (isinstance(value, bpy.types.VectorFont) and value.library is None and value.override_library is None and value.is_property_readonly("filepath"))
    }
    blocks = {path: type(value).__name__ for path, value in live.items() if isinstance(value, bpy.types.ID)}
    colored = tuple(path for path in live if isinstance(sockets[path], bpy.types.NodeSocketColor))
    values = {path: snapshot_value(value) for path, value in live.items() if path not in colored}
    colors = keyed((path, converted_value(tuple[float, float, float, float], node, live[path])) for path in colored)
    return combined(Snapshot.capture(node, own), colors).map(
        lambda members, held: msgspec.structs.replace(source, settings={**members.values, **values}, socket_blocks=blocks, colors=tuple(held.items()), picture=picture, own_scene=own_scene)
    )


def settled_source(effects: SceneEffects, source: NodeSource, /) -> Outcome[NodeSource]:
    """Returns a source with every setting its node has where that leaves some to Blender, read from a node that is gone again."""
    with bpy.context.temp_override(scene=effects.scene), ExitStack() as scratch:
        group = remove_on_exit(scratch, bpy.data.node_groups.remove, new_group(bpy.types.CompositorNodeTree, source.node))
        node = combined(group, bpy_type(bpy.types.Node, source.node)).bind(new_node)
        return combined(node, source_members(effects, source, None, scratch)).bind(lambda held, members: write(held, members).bind(lambda _: node_settings(source, held, effects.scene)))


def copy_group(source: bpy.types.Node, target: bpy.types.Node, scope: ExitStack, /) -> Outcome[None]:
    """Gives a group node a copy of another's group, with what an artist added in it."""

    def copied(tree: bpy.types.NodeTree) -> Outcome[None]:
        made = copy_tree(tree, scope=scope)
        if (before := group_tree(target).to_optional()) is not None:
            scope.callback(set_group_tree, target, before)
        return made.bind(partial(set_group_tree, target))

    return group_tree(source).map(copied).default_value(Ok(None))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PlacedStack", "SceneStacks"]
