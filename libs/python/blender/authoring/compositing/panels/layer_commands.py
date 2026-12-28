"""Commands for changing compositor layer stacks, sources, effects, and masks."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import partial
import itertools
from types import MappingProxyType
from typing import Annotated, Final

import bpy
from expression import Ok, option, Some
from expression.collections import Block
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.files import OpenFiles
from rasm.addons.operators.operator import Call, Invoke, Operator, OperatorType, with_service
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.settings.definitions import PropertyCallbacks, with_callbacks
from rasm.compositing.effects.inputs import captured, defaulted, rebased, restored
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import Entry
from rasm.compositing.panels.effect_commands import Choice
from rasm.compositing.stacks.layers import Adjustment, Edit, IMAGE_OUTPUT, LAYERS, LayerStack, NodeSource, Order, OWNERSHIP, RenderPass, Source, StackLayer, StackTarget, TITLE
from rasm.compositing.stacks.recombination import Recombination, Recombined
from rasm.compositing.stacks.store import LayerStackService, nested_tree, Selection
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.rna.enums import enum_items, EnumItem
from rasm.datablocks.rna.structs import bpy_type, BpyStruct, context_member
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.images import load_image
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.trees.editing import new_node, set_group_tree
from rasm.nodes.trees.keys import KeyedTree
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.lenses import Lens
from rasm.records.transactions import commit, remove_on_exit
from rasm.render.view_layers.selection import rendered_layers

# --- [TYPES] ----------------------------------------------------------------------------


def view_layer_items(_owner: BpyStruct, context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
    """Used view layer items of the context scene."""
    return enum_items((layer.name, layer.name, "") for scene in option.of_optional(context).bind(lambda held: option.of_optional(held.scene)).to_list() for layer in rendered_layers(scene))


class Switched(bpy.types.PropertyGroup):
    """Owned stack selected by node group name, its items the extension's stacks."""

    stack: Annotated[str, bpy.props.EnumProperty(name="Stack", description="Owned layer stack", items=())]


class Copied(bpy.types.PropertyGroup):
    """One layer of another stack, its items the extension's stacks and the chosen stack's layer rows."""

    stack: Annotated[str, bpy.props.EnumProperty(name="Stack", description="Owned layer stack", items=())]
    layer: Annotated[str, bpy.props.EnumProperty(name="Layer", description="Layer of the chosen stack", items=())]


class NodeKind(bpy.types.PropertyGroup):
    """Source node class to create."""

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


class LayerEdit(bpy.types.PropertyGroup):
    """Edit of a layer, its effect, or a mask at either level."""

    action: Annotated[str, bpy.props.EnumProperty(name="Edit", items=enum_items(Edit))]
    layer: Annotated[int, bpy.props.IntProperty(name="Layer", description="Bottom-first layer index", min=0)]
    entry: Annotated[int, bpy.props.IntProperty(name="Effect", description="Effect index within the layer", default=-1, min=-1)]
    mask: Annotated[int, bpy.props.IntProperty(name="Mask", description="Mask index within the blend", default=-1, min=-1)]

    def target(self) -> StackTarget:
        """Address of the item whose indices the operator holds."""
        return StackTarget(layer=self.layer, entry=self.entry if self.entry >= 0 else None, mask=self.mask if self.mask >= 0 else None)


class OutputChoice(bpy.types.PropertyGroup):
    """Enabled source output chosen for one layer."""

    layer: Annotated[int, bpy.props.IntProperty(name="Layer", description="Bottom-first layer index", min=0)]
    output: Annotated[str, bpy.props.StringProperty(name="Output", description="Source output name")]


class PassSourced(bpy.types.PropertyGroup):
    """View layer output a render pass layer reads."""

    layer: Annotated[str, bpy.props.EnumProperty(name="View Layer", description="Source view layer", items=view_layer_items)]
    output: Annotated[str, bpy.props.StringProperty(name="Pass", description="Render Layers output name", default=IMAGE_OUTPUT)]


class RecombinedSourced(bpy.types.PropertyGroup):
    """View layer and the terms a recombined layer sums."""

    layer: Annotated[str, bpy.props.EnumProperty(name="View Layer", description="Source view layer", items=view_layer_items)]
    recombination: Annotated[str, bpy.props.EnumProperty(name="Sum", description="Light passes or light groups summed into beauty", items=enum_items(Recombination))]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [STACKS]


def new_stack(stacking: LayerStackService, call: Call) -> Outcome[OperatorResult]:
    """Create layer stack."""
    return context_member(call.context, bpy.types.Scene).bind(lambda scene: stacking.made(scene, call.context)).map(lambda _: Finished())


def duplicate_stack(stacking: LayerStackService, call: Call) -> Outcome[OperatorResult]:
    """Copy stack with source settings."""

    def copied(scene: bpy.types.Scene, held: tuple[bpy.types.SceneCompositorEffect, bpy.types.NodeTree]) -> Outcome[OperatorResult]:
        with ExitStack() as rollback:
            return commit(stacking.copied(rollback, scene, held[1]).bind(lambda owned_tree: stacking.switched(scene, owned_tree, call.context)).map(lambda _: Finished()), rollback)

    return context_member(call.context, bpy.types.Scene).bind(lambda scene: stacking.head(scene).bind(partial(copied, scene)))


def remove_stack(stacking: LayerStackService, call: Call) -> Outcome[OperatorResult]:
    """Remove the stack's scene effect and release its group when no other user holds it."""

    def remove(scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, tree: bpy.types.NodeTree) -> Outcome[Finished]:
        return (
            catch(scene.compositor_effects.remove, exception=RuntimeError)(entry)
            .map_error(partial(Fault.of, BlenderReason.REFUSED, tree.name))
            .bind(lambda _: remove_ids((tree,) if tree.users == int(tree.use_fake_user) else ()))
            .map(lambda _: Finished())
        )

    return context_member(call.context, bpy.types.Scene).bind(lambda scene: stacking.head(scene).bind(lambda held: remove(scene, *held)))


def switch_stack(stacking: LayerStackService, call: Call[Switched]) -> Outcome[OperatorResult]:
    """Edit another stack."""
    return (
        combined(context_member(call.context, bpy.types.Scene), stacking.named(call.properties.stack))
        .bind(lambda scene, named: stacking.switched(scene, named, call.context))
        .map(lambda _: Finished())
    )


def edit_nested_stack(stacking: LayerStackService, call: Call) -> Outcome[OperatorResult]:
    """Edit selected layer's stack."""
    inner = stacking.selected(call.context).bind(
        lambda held: held.layer.bind(lambda layer: nested_tree(stacking.addon, held.tree, layer).to_result_with(partial(Fault.of, Reason.ABSENT, TITLE, member=layer.node)))
    )
    return combined(context_member(call.context, bpy.types.Scene), inner).bind(lambda scene, inner_tree: stacking.switched(scene, inner_tree, call.context)).map(lambda _: Finished())


# --- [LAYERS]


def clear_layers(stacking: LayerStackService, call: Call) -> Outcome[OperatorResult]:
    """Remove every layer."""
    wrote = stacking.selected(call.context).bind(lambda held: stacking.replaced(call.context, held, LayerStack(), 0))
    return wrote.map(lambda changed: Finished() if changed else Cancelled(reason="Stack holds no layers"))


def copy_layer(stacking: LayerStackService, call: Call[Copied]) -> Outcome[OperatorResult]:
    """Copy one layer of another stack."""

    def chosen(group: bpy.types.NodeTree, record: LayerStack) -> Outcome[bool]:
        layer = Block.of_seq(record.layers).filter(lambda held: held.key == call.properties.layer).try_head()
        return layer.to_result_with(partial(Fault.of, Reason.ABSENT, group.name, member=call.properties.layer)).bind(
            lambda picked: insert_layers(stacking, call.context, (partial(copied_layer, stacking, group, picked),))
        )

    return stacking.named(call.properties.stack).bind(
        lambda group: stacking.read(group).bind(lambda record: chosen(group, record)).map(lambda wrote: Finished() if wrote else Cancelled(reason=f"{group.name} holds no layers"))
    )


def copy_all_layers(stacking: LayerStackService, call: Call[Switched]) -> Outcome[OperatorResult]:
    """Copy layers of another stack with source settings."""
    return stacking.named(call.properties.stack).bind(
        lambda group: stacking.read(group).bind(
            lambda record: insert_layers(stacking, call.context, tuple(partial(copied_layer, stacking, group, layer) for layer in record.layers)).map(
                lambda wrote: Finished() if wrote else Cancelled(reason=f"{group.name} holds no layers")
            )
        )
    )


def add_adjustment_layer(stacking: LayerStackService, call: Call) -> Outcome[OperatorResult]:
    """Add layer processing composite beneath."""
    return insert_layers(stacking, call.context, (partial(sourced_layer, bpy.path.display_name(item_key(Adjustment)), Adjustment()),)).map(lambda _: Finished())


def add_render_pass_layer(stacking: LayerStackService, call: Call[PassSourced]) -> Outcome[OperatorResult]:
    """Add view layer output."""
    source = RenderPass(layer=call.properties.layer, output=call.properties.output)
    return insert_layers(stacking, call.context, (partial(sourced_layer, f"{source.layer} {source.output}", source),)).map(lambda _: Finished())


def add_recombined_layer(stacking: LayerStackService, call: Call[RecombinedSourced]) -> Outcome[OperatorResult]:
    """Add beauty from view layer light."""
    layer, picked = call.properties.layer, call.properties.recombination
    recombination = catch(msgspec.convert, exception=msgspec.ValidationError)({"kind": picked}, Recombination.__value__).map_error(partial(Fault.of, BlenderReason.REFUSED, picked))
    return recombination.bind(lambda chosen: insert_layers(stacking, call.context, (partial(sourced_layer, layer, Recombined(layer=layer, recombination=chosen)),))).map(lambda _: Finished())


def add_node_layer(stacking: LayerStackService, call: Call[NodeKind]) -> Outcome[OperatorResult]:
    """Add source node at first enabled output."""
    return bpy_type(bpy.types.Node, call.properties.node).bind(lambda kind: insert_layers(stacking, call.context, (partial(noded_layer, stacking, kind, Ok),))).map(lambda _: Finished())


def add_nested_stack(stacking: LayerStackService, call: Call[Switched]) -> Outcome[OperatorResult]:
    """Add stack as source."""
    return (
        stacking
        .named(call.properties.stack)
        .bind(lambda group: insert_layers(stacking, call.context, (partial(noded_layer, stacking, bpy.types.CompositorNodeGroup, lambda node: set_group_tree(node, group)),)))
        .map(lambda _: Finished())
    )


def add_media(stacking: LayerStackService, call: Call) -> Outcome[OperatorResult]:
    """Add image or movie files."""
    images = accumulated(load_image(path) for path in call.paths)
    return images.bind(
        lambda found: insert_layers(
            stacking, call.context, tuple(partial(noded_layer, stacking, bpy.types.CompositorNodeImage, lambda node, image=image: write(node, {"image": image})) for image in found)
        )
    ).map(lambda _: Finished())


def insert_layers(stacking: LayerStackService, context: bpy.types.Context, layers: tuple[Callable[[ExitStack, bpy.types.NodeTree, Identifier], Outcome[StackLayer]], ...]) -> Outcome[bool]:
    """Inserts layers after the active layer under fresh keys."""

    def insert(held: Selection) -> Outcome[bool]:
        keys, at = tuple(itertools.islice(held.record.fresh(), len(layers))), min(held.active + 1, len(held.record.layers))

        with ExitStack() as rollback:
            added = accumulated(layer(rollback, held.tree, key) for layer, key in zip(layers, keys))
            return commit(
                added.bind(lambda made: stacking.replaced(context, held, LayerStack((*held.record.layers[:at], *made, *held.record.layers[at:])), at + len(made) - 1 if made else held.active)),
                rollback,
            )

    return stacking.selected(context).bind(insert)


def sourced_layer(name: str, source: Source, _scope: ExitStack, _tree: bpy.types.NodeTree, key: Identifier) -> Outcome[StackLayer]:
    """Layer under key whose source no node holds."""
    return Ok(StackLayer(key=key, name=name, source=source))


def copied_layer(stacking: LayerStackService, source: bpy.types.NodeTree, layer: StackLayer, scope: ExitStack, tree: bpy.types.NodeTree, key: Identifier) -> Outcome[StackLayer]:
    """Copy of a layer of the `source` stack under key, with the settings of its source node there."""
    copy = msgspec.structs.replace(layer, key=key)
    return accumulated(
        Snapshot.capture(node).bind(
            lambda snapshot_val: remove_on_exit(scope, tree.nodes.remove, new_node(tree, type(node))).bind(
                lambda made: snapshot_val.apply(made).outcome.bind(lambda _: OwnershipTag(key=copy.node).write(stacking.addon.manifest.id, made))
            )
        )
        for node in option.of_optional(KeyedTree.of(source, stacking.addon.manifest.id).nodes.get(layer.node)).to_list()
    ).map(lambda _: copy)


def noded_layer(
    stacking: LayerStackService, kind: type[bpy.types.Node], setup: Callable[[bpy.types.Node], Outcome[object]], scope: ExitStack, tree: bpy.types.NodeTree, key: Identifier
) -> Outcome[StackLayer]:
    """Layer of a new owned source node set up by `setup`, reading the node's first enabled output."""

    def first(node: bpy.types.Node) -> Outcome[StackLayer]:
        output = Block.of_seq(node.outputs).filter(lambda socket: socket.enabled).try_head().to_result_with(partial(Fault.of, Reason.ABSENT, kind, member="outputs"))
        return output.map(lambda socket: StackLayer(key=key, name=node.bl_label, source=NodeSource(node=node.bl_idname, output=socket.name)))

    return remove_on_exit(scope, tree.nodes.remove, new_node(tree, kind)).bind(
        lambda node: OwnershipTag(key=item_key(key, StackLayer.source)).write(stacking.addon.manifest.id, node).bind(lambda _: setup(node)).bind(lambda _: first(node))
    )


# --- [EDITS]


def select_output(stacking: LayerStackService, call: Call[OutputChoice]) -> Outcome[OperatorResult]:
    """Set layer source output."""
    index, output = call.properties.layer, call.properties.output

    def chosen(held: Selection, layer: StackLayer) -> Outcome[bool]:
        match layer.source:
            case RenderPass() | NodeSource() as source:
                return stacking.rewritten(call.context, held, object, Lens((LAYERS, index, StackLayer.source)), lambda _: msgspec.structs.replace(source, output=output), index)
            case _:
                return Ok(False)

    wrote = stacking.selected(call.context).bind(lambda held: held.record.layer(index).bind(lambda layer: chosen(held, layer)))
    return wrote.map(lambda changed: Finished() if changed else Cancelled(reason=f"Layer reads {output}"))


def add_mask(stacking: LayerStackService, call: Call[LayerEdit]) -> Outcome[OperatorResult]:
    """Add mask to layer or effect blend."""
    target = LayerEdit.target(call.properties)
    return (
        stacking
        .selected(call.context)
        .bind(lambda selected: selected.record.masked(target, 1).bind(lambda record: stacking.replaced(call.context, selected, record, target.layer)))
        .map(lambda _: Finished())
    )


def edit_layer(stacking: LayerStackService, call: Call[LayerEdit]) -> Outcome[OperatorResult]:
    """Remove, duplicate, move, or reset a layer, effect, or mask, its input values following it."""
    addon, context, edit = stacking.addon, call.context, Edit[call.properties.action]

    def structural(scene: bpy.types.Scene, held: Selection, target: StackTarget) -> Outcome[tuple[bool, Order]]:
        done = held.record.edited(edit, target, lambda record: stacking.rows.offering(type(record)).bind(lambda row: row.seeded(scene)))
        return done.bind(lambda parts: stacking.replaced(context, held, parts[0], parts[1]).map(lambda changed: (changed, parts[2])))

    def reindexed(scene: bpy.types.Scene, held: Selection, target: StackTarget, base: Identifier) -> Outcome[bool]:
        def moved(values: Snapshot, done: tuple[bool, Order]) -> Outcome[bool]:
            changed, order = done
            routes = tuple((item_key(base, prior + 1), item_key(base, new + 1)) for new, old in enumerate(order) if old != Some(new) for prior in old.to_list())
            defaults = (defaulted(addon, held.entry, item_key(base, new + 1)) for new, old in enumerate(order) if old.is_none())
            return accumulated((*((restored(addon, held.entry, rebased(values, *routes)),) if routes else ()), *defaults)).map(lambda wrote: changed or any(wrote))

        return captured(addon, held.entry, base).bind(lambda values: structural(scene, held, target).bind(lambda done: moved(values, done)))

    def duplicated(held: Selection, layer: StackLayer) -> Outcome[bool]:
        def copied(values: Snapshot, after: Selection) -> Outcome[bool]:
            return after.layer.bind(lambda made: restored(addon, after.entry, rebased(values, (layer.key, made.key))))

        return captured(addon, held.entry, layer.key).bind(
            lambda values: insert_layers(stacking, context, (partial(copied_layer, stacking, held.tree, layer),)).bind(
                lambda changed: stacking.selected(context).bind(lambda after: copied(values, after)).map(lambda _: changed)
            )
        )

    target = LayerEdit.target(call.properties)

    def applied(scene: bpy.types.Scene, held: Selection) -> Outcome[bool]:
        within = held.record.layer
        match target.entry, target.mask, edit:
            case None, None, Edit.DUPLICATE:
                return within(target.layer).bind(lambda layer: duplicated(held, layer))
            case None, None, Edit.RESET:
                return within(target.layer).bind(lambda layer: structural(scene, held, target).bind(lambda done: defaulted(addon, held.entry, layer.key).map(lambda wrote: done[0] | wrote)))
            case None, None, _:
                return structural(scene, held, target).map(lambda done: done[0])
            case _:
                return within(target.layer).bind(lambda layer: reindexed(scene, held, target, target.prefix(layer.key)))

    return (
        combined(context_member(context, bpy.types.Scene), stacking.selected(context))
        .bind(applied)
        .map(lambda changed: Finished() if changed else Cancelled(reason=f"{bpy.path.display_name(edit.name.lower())} changes nothing"))
    )


def add_effect_to_layer(stacking: LayerStackService, call: Call[Choice]) -> Outcome[OperatorResult]:
    """Add chosen effect to selected layer."""
    return (
        combined(stacking.rows.offering(call.properties.kind).bind(lambda found: context_member(call.context, bpy.types.Scene).bind(found.seeded)), stacking.selected(call.context))
        .bind(lambda record, selected: stacking.appended(call.context, selected, Entry(record)))
        .map(lambda _: Finished())
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

STACK_COMMANDS: Final = (duplicate_stack, switch_stack, edit_nested_stack, copy_layer, copy_all_layers, clear_layers, remove_stack)
LAYER_SOURCES: Final = (add_adjustment_layer, add_render_pass_layer, add_recombined_layer, add_node_layer, add_nested_stack, add_media)


def operators(addon: Addon, stacking: Callable[[Addon], Outcome[LayerStackService]], accepted: tuple[CompositorEffect, ...], /) -> Mapping[object, OperatorType]:
    """Builds the operator of every stack command once for an extension."""

    def command[T: bpy.types.PropertyGroup](
        body: Callable[[LayerStackService, Call[T]], Outcome[OperatorResult]], form: type[T] | None = None, invoke: Invoke[T] | None = None
    ) -> tuple[object, OperatorType]:
        return body, Operator[T](form=form, run=with_service(stacking, body), invoke=invoke)

    def stacks(_owner: BpyStruct, _context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
        return enum_items((tree.name, tree.name, "") for tree, _ in OWNERSHIP.blocks(addon.manifest.id))

    def layers(owner: Copied, _context: bpy.types.Context | None) -> tuple[EnumItem, ...]:
        return enum_items(
            (row.key, row.name, "") for service in stacking(addon).to_option().to_list() for tree in service.named(owner.stack).to_option().to_list() for row in service.layer_rows.struct(tree).layers
        )

    switched, copied = with_callbacks(Switched, stack=PropertyCallbacks(items=stacks)), with_callbacks(Copied, stack=PropertyCallbacks(items=stacks), layer=PropertyCallbacks[Copied](items=layers))
    chosen = with_callbacks(Choice, kind=PropertyCallbacks(items=enum_items((row.kind, row.title, row.description) for row in accepted)))
    extensions = tuple(sorted(set(bpy.path.__dict__.get("extensions_image", ())) | set(bpy.path.__dict__.get("extensions_movie", ()))))
    return MappingProxyType(
        dict((
            *(command(body) for body in (new_stack, duplicate_stack, edit_nested_stack, clear_layers, remove_stack, add_adjustment_layer)),
            *(command(body, switched, Popup.search()) for body in (switch_stack, copy_all_layers, add_nested_stack)),
            command(copy_layer, copied, Popup.dialog()),
            command(add_render_pass_layer, PassSourced, Popup.dialog()),
            command(add_recombined_layer, RecombinedSourced, Popup.dialog()),
            command(add_node_layer, NodeKind, Popup.search()),
            command(add_media, invoke=OpenFiles(extensions=lambda _: extensions)),
            command(select_output, OutputChoice),
            *(command(body, LayerEdit) for body in (add_mask, edit_layer)),
            command(add_effect_to_layer, chosen),
        ))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LAYER_SOURCES", "STACK_COMMANDS", "LayerEdit", "OutputChoice", "add_effect_to_layer", "add_mask", "edit_layer", "new_stack", "operators", "select_output"]
