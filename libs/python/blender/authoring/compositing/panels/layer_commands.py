"""Commands that change the layer stacks of a scene."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from enum import Enum
from functools import cached_property, partial
from typing import Annotated

import bpy
from expression import Ok, option
import msgspec

from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.files import OpenFiles
from rasm.addons.operators.operator import Call, Operator, OperatorType
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.settings.definitions import PropertyCallbacks, with_callbacks
from rasm.compositing.effects.catalog import SceneEffects
from rasm.compositing.effects.declaration import CompositorEffect, Entry
from rasm.compositing.effects.entries import Toward
from rasm.compositing.operations.blending import Blend, BlendMask
from rasm.compositing.operations.masks import TrackMatte
from rasm.compositing.panels.effect_commands import EffectCommands
from rasm.compositing.stacks.layers import Adjustment, IMAGE_OUTPUT, LayerStack, NodeSource, RenderPass, Source, StackLayer, StackPlace, structure
from rasm.compositing.stacks.recombination import LightGroups, Lobes, Recombined
from rasm.compositing.stacks.store import PlacedStack, SceneStacks
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.rna.enums import enum_items, EnumItem
from rasm.datablocks.rna.structs import bpy_type, BpyStruct
from rasm.datablocks.rna.writes import write
from rasm.image_data.images import load_image
from rasm.nodes.trees.editing import group_tree, new_node, set_group_tree
from rasm.nodes.trees.keys import KeyedTree
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason, typed
from rasm.records.transactions import commit, remove_on_exit
from rasm.render.view_layers.selection import rendered_layers

# --- [TYPES] ----------------------------------------------------------------------------


class Edit(Enum):
    """Edit of a layer, an effect or a mask, valued by its button icon."""

    REMOVE = "REMOVE"
    DUPLICATE = "DUPLICATE"
    UP = "TRIA_UP"
    DOWN = "TRIA_DOWN"
    RESET = "LOOP_BACK"
    SOLO = "SOLO_ON"
    MATTE = "MOD_MASK"


def view_layer_items(_owner: BpyStruct, context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
    """Lists the view layers of the context scene that render."""
    scene = None if context is None else context.scene
    return enum_items((layer.name, layer.name, "") for layer in (() if scene is None else rendered_layers(scene)))


class StackChoice(bpy.types.PropertyGroup):
    """A layer stack of the file."""

    stack: Annotated[str, bpy.props.EnumProperty(name="Stack", description="Layer stack", items=())]


class LayerChoice(StackChoice):
    """A layer of a stack of the file."""

    layer: Annotated[str, bpy.props.EnumProperty(name="Layer", description="Layer of the chosen stack", items=())]


class LayerTarget(bpy.types.PropertyGroup):
    """A layer, an effect in it or a mask on the blend of either, by their keys."""

    layer: Annotated[str, bpy.props.StringProperty(name="Layer", description="Key of the layer")]
    effect: Annotated[str, bpy.props.StringProperty(name="Effect", description="Key of the effect in the layer")]
    mask: Annotated[str, bpy.props.StringProperty(name="Mask", description="Key of the mask on the blend")]
    action: Annotated[str, bpy.props.EnumProperty(name="Edit", items=enum_items(Edit))]
    output: Annotated[str, bpy.props.StringProperty(name="Output", description="Output of the source node")]


class LayerEffectChoice(bpy.types.PropertyGroup):
    """An effect to add to the selected layer."""

    kind: Annotated[str, bpy.props.EnumProperty(name="Effect", description="Effect to add", items=())]


class PassSource(bpy.types.PropertyGroup):
    """Output of a view layer."""

    layer: Annotated[str, bpy.props.EnumProperty(name="View Layer", description="Source view layer", items=view_layer_items)]
    output: Annotated[str, bpy.props.StringProperty(name="Pass", description="Render Layers output name", default=IMAGE_OUTPUT)]


class RecombinedSource(bpy.types.PropertyGroup):
    """View layer whose beauty a layer adds up again."""

    layer: Annotated[str, bpy.props.EnumProperty(name="View Layer", description="Source view layer", items=view_layer_items)]
    groups: Annotated[bool, bpy.props.BoolProperty(name="Light Groups", description="Add up the light groups in place of the light passes")]


class NodeKind(bpy.types.PropertyGroup):
    """Class of a source node."""

    node: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Node Type",
            description="Compositor node class of the source",
            items=enum_items(
                (struct.identifier, struct.name, struct.description)
                for kind in (getattr(bpy.types, name) for name in dir(bpy.types))
                if isinstance(kind, type) and issubclass(kind, bpy.types.CompositorNode) and kind.is_registered_node_type()
                for struct in (kind.bl_rna,)
            ),
        ),
    ]


class LayerCommands(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Commands of the layer stacks a scene has, on the stack that runs."""

    commands: EffectCommands
    accepted: tuple[CompositorEffect, ...]

    # --- [SELECTION]

    def stacks[F: bpy.types.PropertyGroup](self, call: Call[F], /) -> Outcome[SceneStacks]:
        """Returns the stacks of the context scene."""
        return self.commands.called(call).map(SceneStacks)

    def running[F: bpy.types.PropertyGroup](self, call: Call[F], /) -> Outcome[PlacedStack]:
        """Returns the stack that runs in the context scene."""
        return self.stacks(call).bind(SceneStacks.find)

    def _every(self, namespace: str, /) -> dict[str, PlacedStack]:
        scenes = (SceneStacks(SceneEffects(scene, self.commands.catalog, namespace)) for scene in bpy.data.scenes)
        return {f"{stack.scene.name_full}/{stack.owner.name}": stack for stacks in scenes for stack in stacks.entries()}

    def chosen[F: StackChoice](self, call: Call[F], /) -> Outcome[PlacedStack]:
        """Returns the stack a form names."""
        found = self._every(call.addon.manifest.id).get(call.properties.stack)
        return option.of_optional(found).to_result_with(partial(Fault.of, Reason.ABSENT, "layer stacks", member=call.properties.stack))

    # --- [STACKS]

    def new_stack(self, call: Call) -> Outcome[OperatorResult]:
        """Create layer stack."""
        return self.stacks(call).bind(SceneStacks.add).map(lambda _: Finished())

    def duplicate_stack(self, call: Call) -> Outcome[OperatorResult]:
        """Copy stack with its values and keyframes."""
        return self.stacks(call).bind(lambda stacks: stacks.find().bind(lambda held: stacks.duplicate(held.owner.name))).map(lambda _: Finished())

    def remove_stack(self, call: Call) -> Outcome[OperatorResult]:
        """Remove stack with its keyframes."""
        return self.stacks(call).bind(lambda stacks: stacks.find().bind(lambda held: stacks.remove(held.owner.name))).map(lambda _: Finished())

    def switch_stack(self, call: Call[StackChoice]) -> Outcome[OperatorResult]:
        """Run another stack of this scene."""
        switched = combined(self.stacks(call), self.chosen(call)).bind(lambda stacks, held: stacks.switch(held.owner.name))
        return switched.map(lambda changed: Finished() if changed else Cancelled(reason="This stack runs already"))

    def edit_nested_stack(self, call: Call) -> Outcome[OperatorResult]:
        """Run the stack the selected layer shows."""

        def shown(stacks: SceneStacks, held: PlacedStack, layer: StackLayer, tree: bpy.types.NodeTree) -> Outcome[bool]:
            source = option.of_optional(KeyedTree.of(tree, held.namespace).nodes.get(layer.node)).bind(group_tree).to_optional()
            inner = next((stack for stack in stacks.entries() if source is not None and stack.owner.node_group == source), None)
            return option.of_optional(inner).to_result_with(partial(Fault.of, Reason.ABSENT, layer.name, member="a layer stack of this scene")).bind(lambda stack: stacks.switch(stack.owner.name))

        return (
            combined(self.stacks(call), self.running(call))
            .bind(lambda stacks, held: combined(selected_layer(held), held.group).bind(lambda layer, tree: shown(stacks, held, layer, tree)))
            .map(lambda _: Finished())
        )

    # --- [SOURCES]

    def _added[F: bpy.types.PropertyGroup](
        self, call: Call[F], layer: StackLayer, setup: Callable[[PlacedStack, StackLayer, ExitStack], Outcome[StackLayer]] = lambda _stack, made, _scope: Ok(made), /
    ) -> Outcome[OperatorResult]:
        def added(stack: PlacedStack) -> Outcome[OperatorResult]:
            def grown(held: LayerStack, wanted: LayerStack, rollback: ExitStack) -> Outcome[None]:
                made = next(found for found in wanted.layers if found.key not in {layer.key for layer in held.layers})
                return setup(stack, made, rollback).bind(lambda ready: stack.write(wanted.changed(made.key, lambda _: ready), scope=rollback)).bind(lambda _: select_layer(stack, made.key))

            with ExitStack() as rollback:
                wrote = stack.read().bind(lambda held: held.added(selected_place(stack), layer).bind(lambda wanted: grown(held, wanted, rollback)))
                return commit(wrote.map(lambda _: Finished()), rollback)

        return self.running(call).bind(added)

    def _noded[F: bpy.types.PropertyGroup](self, call: Call[F], kind: type[bpy.types.Node], fill: Callable[[bpy.types.Node], Outcome[object]] = Ok, /) -> Outcome[OperatorResult]:
        def placed(stack: PlacedStack, layer: StackLayer, scope: ExitStack) -> Outcome[StackLayer]:
            def ready(node: bpy.types.Node) -> Outcome[StackLayer]:
                output = next((socket.name for socket in node.outputs if socket.enabled), None)
                found = option.of_optional(output).to_result_with(partial(Fault.of, Reason.ABSENT, kind, member="outputs"))
                return found.map(lambda name: msgspec.structs.replace(layer, name=node.bl_label, source=NodeSource(node=node.bl_idname, output=name)))

            return stack.group.bind(lambda tree: remove_on_exit(scope, tree.nodes.remove, new_node(tree, kind))).bind(
                lambda node: OwnershipTag(key=layer.node).write(stack.namespace, node).bind(lambda _: fill(node)).bind(lambda _: ready(node))
            )

        return self._added(call, StackLayer(name=kind.__name__, source=NodeSource(node=kind.__name__, output=IMAGE_OUTPUT)), placed)

    def _sourced[F: bpy.types.PropertyGroup](self, call: Call[F], name: str, source: Source, /) -> Outcome[OperatorResult]:
        return self._added(call, StackLayer(name=name, source=source))

    def add_adjustment_layer(self, call: Call) -> Outcome[OperatorResult]:
        """Add layer that changes the composite beneath."""
        return self._sourced(call, "Adjustment", Adjustment())

    def add_render_pass_layer(self, call: Call[PassSource]) -> Outcome[OperatorResult]:
        """Add view layer output."""
        return self._sourced(call, f"{call.properties.layer} {call.properties.output}", RenderPass(layer=call.properties.layer, output=call.properties.output))

    def add_recombined_layer(self, call: Call[RecombinedSource]) -> Outcome[OperatorResult]:
        """Add beauty from view layer light."""
        return self._sourced(call, call.properties.layer, Recombined(layer=call.properties.layer, recombination=LightGroups() if call.properties.groups else Lobes()))

    def add_node_layer(self, call: Call[NodeKind]) -> Outcome[OperatorResult]:
        """Add source node at its first output."""
        return bpy_type(bpy.types.Node, call.properties.node).bind(lambda kind: self._noded(call, kind))

    def add_nested_stack(self, call: Call[StackChoice]) -> Outcome[OperatorResult]:
        """Add stack as source, with the values it has now."""

        def nested(stacks: SceneStacks, inner: PlacedStack, node: bpy.types.Node) -> Outcome[bool]:
            held = combined(typed(bpy.types.CompositorNodeGroup, "nested stack", node), combined(inner.group, inner.read()).outcome)
            return held.bind(
                lambda group, found: set_group_tree(group, found[0]).bind(
                    lambda _: PlacedStack(scene=stacks.effects.scene, owner=group, namespace=inner.namespace, catalog=inner.catalog).write(found[1])
                )
            )

        return combined(self.stacks(call), self.chosen(call)).bind(lambda stacks, inner: self._noded(call, bpy.types.CompositorNodeGroup, partial(nested, stacks, inner)))

    def add_media(self, call: Call) -> Outcome[OperatorResult]:
        """Add image or movie files."""
        added = completed(load_image(path).bind(lambda image: self._noded(call, bpy.types.CompositorNodeImage, lambda node: write(node, {"image": image}))) for path in call.paths)
        return added.map(lambda _: Finished())

    # --- [LAYERS]

    def clear_layers(self, call: Call) -> Outcome[OperatorResult]:
        """Remove every layer."""
        return self.running(call).bind(lambda stack: stack.write(LayerStack())).map(lambda changed: Finished() if changed else Cancelled(reason="Stack holds no layers"))

    def copy_layer(self, call: Call[LayerChoice]) -> Outcome[OperatorResult]:
        """Copy one layer of another stack with its keyframes."""
        return combined(self.running(call), self.chosen(call)).bind(lambda stack, origin: copy_layers(stack, origin, (call.properties.layer,))).map(lambda _: Finished())

    def copy_all_layers(self, call: Call[StackChoice]) -> Outcome[OperatorResult]:
        """Copy the layers of another stack with their keyframes."""

        def copied(stack: PlacedStack, origin: PlacedStack) -> Outcome[OperatorResult]:
            made = origin.structure().bind(lambda held: copy_layers(stack, origin, tuple(layer.key for layer in held.layers)))
            return made.map(lambda keys: Finished() if keys else Cancelled(reason=f"{call.properties.stack} holds no layers"))

        return combined(self.running(call), self.chosen(call)).bind(copied)

    def select_output(self, call: Call[LayerTarget]) -> Outcome[OperatorResult]:
        """Set layer source output."""
        output = call.properties.output

        def sourced(layer: StackLayer) -> StackLayer:
            match layer.source:
                case RenderPass() | NodeSource() as source:
                    return msgspec.structs.replace(layer, source=msgspec.structs.replace(source, output=output))
                case _:
                    return layer

        changed = self.running(call).bind(lambda stack: stack.change(lambda held: Ok(held.changed(call.properties.layer, sourced))))
        return changed.map(lambda wrote: Finished() if wrote else Cancelled(reason=f"Layer reads {output}"))

    # --- [EDITS]

    def add_mask(self, call: Call[LayerTarget]) -> Outcome[OperatorResult]:
        """Add mask to layer or effect blend."""
        return self.running(call).bind(lambda stack: stack.change(lambda held: held.added(targeted(call.properties), BlendMask()))).map(lambda _: Finished())

    def add_effect_to_layer(self, call: Call[LayerEffectChoice]) -> Outcome[OperatorResult]:
        """Add chosen effect to selected layer, at its place in the processing order."""

        def added(stack: PlacedStack, effect: CompositorEffect) -> Outcome[bool]:
            catalog = self.commands.catalog

            def ranked(held: LayerStack, layer: StackLayer, entry: Entry) -> Outcome[LayerStack]:
                order = accumulated(catalog.find(type(found.record)).map(lambda one: one.kind) for found in layer.effects)
                return order.bind(lambda kinds: held.added(StackPlace(layer.key), entry, catalog.position(kinds, effect)))

            return combined(selected_layer(stack), effect.seeded(stack.scene).map(Entry)).bind(lambda layer, entry: stack.change(lambda held: ranked(held, layer, entry)))

        return combined(self.running(call), self.commands.catalog.find(call.properties.kind)).bind(added).map(lambda _: Finished())

    def edit_layer(self, call: Call[LayerTarget]) -> Outcome[OperatorResult]:
        """Remove, duplicate, move or reset a layer, effect or mask, or show a layer alone or through the one beneath."""
        place, edit = targeted(call.properties), Edit[call.properties.action]

        def edited(stack: PlacedStack, held: LayerStack) -> Outcome[LayerStack]:
            match edit:
                case Edit.REMOVE | Edit.DUPLICATE:
                    return held.removed(place)
                case Edit.UP | Edit.DOWN:
                    keys = held.siblings(place)
                    toward = Toward.UP if (edit is Edit.UP) != (place.effect is None and place.mask is None) else Toward.DOWN
                    return held.moved(place, toward.stepped(keys.index(place.leaf), len(keys)))
                case Edit.RESET:
                    return self._reset(stack, held, place)
                case Edit.SOLO:
                    return Ok(held.changed(place.layer, lambda layer: msgspec.structs.replace(layer, solo=not layer.solo)))
                case Edit.MATTE:
                    return Ok(held.changed(place.layer, lambda layer: msgspec.structs.replace(layer, matte=TrackMatte() if layer.matte is None else None)))

        def applied(stack: PlacedStack) -> Outcome[bool]:
            return stack.duplicate(place).map(lambda _: True) if edit is Edit.DUPLICATE else stack.change(partial(edited, stack))

        return self.running(call).bind(applied).map(lambda changed: Finished() if changed else Cancelled(reason=f"{bpy.path.display_name(edit.name.lower())} changes nothing"))

    def _reset(self, stack: PlacedStack, held: LayerStack, place: StackPlace, /) -> Outcome[LayerStack]:
        catalog = self.commands.catalog

        def seeded(entry: Entry) -> Outcome[Entry]:
            return catalog.find(type(entry.record)).bind(lambda effect: effect.seeded(stack.scene)).map(lambda record: Entry(record, blend=Blend(), key=entry.key))

        if place.mask is not None:
            return Ok(held.replaced(place, BlendMask(key=place.mask)))
        if place.effect is not None:
            return seeded(held.effects[place.effect][1]).map(partial(held.replaced, place))
        plain = structure(held, catalog).bind(lambda found: found.layer(place.layer))
        return plain.map(lambda layer: held.changed(place.layer, lambda _: msgspec.structs.replace(layer, blend=Blend(), matte=None)))

    # --- [OPERATORS]

    @cached_property
    def operators(self) -> dict[str, OperatorType]:
        """Every command by the name of its method."""

        def stacks(_owner: BpyStruct, _context: bpy.types.Context | None, namespace: str) -> tuple[EnumItem, ...]:
            return enum_items((name, name, "") for name in self._every(namespace))

        def layers(owner: LayerChoice, _context: bpy.types.Context | None, namespace: str) -> tuple[EnumItem, ...]:
            held = option.of_optional(self._every(namespace).get(owner.stack)).to_list()
            return enum_items((layer.key, layer.name, "") for stack in held for found in stack.structure().to_option().to_list() for layer in found.layers)

        def choosing[T: StackChoice](form: type[T], run: Callable[[Call[T]], Outcome[OperatorResult]], popup: Popup) -> Operator[T]:
            return Operator(
                form=form,
                run=run,
                invoke=popup,
                callbacks=lambda addon: {
                    "stack": PropertyCallbacks(items=lambda owner, context: stacks(owner, context, addon.manifest.id)),
                    **({"layer": PropertyCallbacks(items=lambda owner, context: layers(owner, context, addon.manifest.id))} if issubclass(form, LayerChoice) else {}),
                },
            )

        effect = with_callbacks(LayerEffectChoice, kind=PropertyCallbacks(items=enum_items((held.kind, held.title, held.description) for held in self.accepted)))
        suffixes = tuple(sorted({*bpy.path.__dict__["extensions_image"], *bpy.path.__dict__["extensions_movie"]}))
        made: tuple[OperatorType, ...] = (
            *(Operator(run=run) for run in (self.new_stack, self.duplicate_stack, self.remove_stack, self.edit_nested_stack, self.clear_layers, self.add_adjustment_layer)),
            *(choosing(StackChoice, run, Popup.search()) for run in (self.switch_stack, self.copy_all_layers, self.add_nested_stack)),
            choosing(LayerChoice, self.copy_layer, Popup.dialog()),
            Operator(form=PassSource, run=self.add_render_pass_layer, invoke=Popup.dialog()),
            Operator(form=RecombinedSource, run=self.add_recombined_layer, invoke=Popup.dialog()),
            Operator(form=NodeKind, run=self.add_node_layer, invoke=Popup.search()),
            Operator(run=self.add_media, invoke=OpenFiles(extensions=lambda _: suffixes)),
            *(Operator(form=LayerTarget, run=run) for run in (self.select_output, self.add_mask, self.edit_layer)),
            Operator(form=effect, run=self.add_effect_to_layer),
        )
        return {operator.key: operator for operator in made}


# --- [OPERATIONS] -----------------------------------------------------------------------


def targeted(form: LayerTarget, /) -> StackPlace:
    """Returns the place a form names."""
    return StackPlace(form.layer, form.effect or None, form.mask or None)


def selected_layer(stack: PlacedStack, /) -> Outcome[StackLayer]:
    """Returns the layer whose panel, or an item in it, is active in the interface of the stack's group, the top one otherwise."""

    def found(tree: bpy.types.NodeTree, held: LayerStack, panels: Mapping[str, bpy.types.NodeTreeInterfacePanel]) -> Outcome[StackLayer]:
        lineage = ancestry(tree.interface.active)
        layer = next((layer for layer in held.layers if panels.get(layer.key) in lineage), held.layers[-1] if held.layers else None)
        return option.of_optional(layer).to_result_with(partial(Fault.of, Reason.ABSENT, tree.name, member="layers"))

    return combined(stack.group, stack.structure(), stack.panels()).bind(found)


def selected_place(stack: PlacedStack, /) -> StackPlace | None:
    """Returns the place of the selected layer, which a new one goes above."""
    return selected_layer(stack).map(lambda layer: StackPlace(layer.key)).to_option().to_optional()


def copy_layers(stack: PlacedStack, origin: PlacedStack, keys: tuple[str, ...], /) -> Outcome[tuple[None, ...]]:
    """Copies layers of another stack above the selected one, each above the one before it."""
    return completed(stack.duplicate(StackPlace(key), source=origin, onto=selected_place(stack)).bind(lambda made: select_layer(stack, made.layer)) for key in keys)


def ancestry(item: bpy.types.NodeTreeInterfaceItem | None, /) -> tuple[bpy.types.NodeTreeInterfaceItem, ...]:
    """Returns an interface item and the panels that hold it, the nearest first."""
    return () if item is None else (item, *ancestry(item.parent))


def select_layer(stack: PlacedStack, key: str, /) -> Outcome[None]:
    """Makes the panel of a layer the active one of the stack's group."""

    def selected(tree: bpy.types.NodeTree, panels: Mapping[str, bpy.types.NodeTreeInterfacePanel]) -> Outcome[None]:
        return Ok(None) if key not in panels else write(tree.interface, {"active": panels[key]}).map(lambda _: None)

    return combined(stack.group, stack.panels()).bind(selected)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
