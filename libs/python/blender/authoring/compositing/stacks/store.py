"""Layer stacks of a scene: their rows, selection and edits as the scene keeps them, and the native outputs a layer reads."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack, nullcontext
from functools import cache, cached_property, partial
import itertools
from types import GenericAlias
from typing import Annotated, Final

import bpy
from expression import NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import Seq, seq
import msgspec
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.callbacks import Handler, Subscription
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.compositing.effects.camera_inputs import CameraFrame, FRAME, FRAMING
from rasm.compositing.effects.entries import EXECUTING
from rasm.compositing.effects.inputs import captured, defaulted, entered, restored, snapshot, valued
from rasm.compositing.effects.presets import Valued
from rasm.compositing.effects.records import CompositorRecord, Entry, Mix
from rasm.compositing.effects.registration import SceneEffects
from rasm.compositing.operations.blending import OPACITY
from rasm.compositing.stacks.graph import planned, TermFiltering
from rasm.compositing.stacks.layers import Adjustment, EFFECTS, effects_lens, LAYERS, LayerStack, NodeSource, OWNERSHIP, RenderPass, StackLayer, StoredLayer, TITLE
from rasm.compositing.stacks.recombination import LightGroups, Recombined
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import bpy_type, context_member, PropertyCollection
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.nodes.groups.definitions import NodeGroup
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.items import ordered_items
from rasm.nodes.trees.editing import new_group, new_node
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.rasters.color import processors
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason, typed
from rasm.records.fields import Identifier
from rasm.records.lenses import Lens
from rasm.records.transactions import commit, remove_on_exit
from rasm.render.compositor_effects import add_effect, move_effect
from rasm.render.files.nodes import output_ports, OutputPorts, render_layers
from rasm.render.view_layers.passes import enable_passes, PassFlags, PassRequest

# --- [VALUES] ---------------------------------------------------------------------------

FRAME_KEYS: Final = frozenset(socket.key for socket in FRAME)


class StackView(bpy.types.PropertyGroup):
    """Screen's active layer index, bottom-first layer order."""

    active: Annotated[int, bpy.props.IntProperty(name="Active Layer", description="Bottom-first index of the edited layer", min=0)]


VIEW: Final = Attachment(key=f"{OWNERSHIP.key}_view", form=StackView, owner=bpy.types.Screen)

# --- [TYPES] ----------------------------------------------------------------------------


class Selection(msgspec.Struct, frozen=True, kw_only=True):
    """Head entry, its owned stack and record, and the screen's active layer index."""

    entry: bpy.types.SceneCompositorEffect
    tree: bpy.types.NodeTree
    record: LayerStack
    active: int

    @property
    def layer(self) -> Outcome[StackLayer]:
        """Active layer."""
        return self.record.layer(self.active)


class LayerRow(bpy.types.PropertyGroup):
    """List row of one layer under the layer's name, its order and flags the stack composites by."""

    key: Annotated[str, bpy.props.StringProperty(name="Identifier", description="Layer key its inputs and nodes sit under", options={"HIDDEN"})]
    visible: Annotated[bool, bpy.props.BoolProperty(name="Visible", description="Composite layer", default=True, options=set())]
    solo: Annotated[bool, bpy.props.BoolProperty(name="Solo", description="Composite soloed layers alone", options=set())]
    matte: Annotated[bool, bpy.props.BoolProperty(name="Matte", description="Track the layer beneath as this layer's matte", options=set())]


class LayerRows(bpy.types.PropertyGroup):
    """Layer rows of one stack, bottom first."""

    layers: Annotated[PropertyCollection[LayerRow], bpy.props.CollectionProperty(type=LayerRow, name="Layers", description="Layers bottom first")]


class LayerStackService(msgspec.Struct, frozen=True, kw_only=True):
    """Layer stacks bound to one extension: offered effects, optional term filter, stored layer map, layer rows, view attachment, and pass flags."""

    addon: Addon
    rows: SceneEffects
    filtering: Option[TermFiltering]
    store: RecordProperty[Mapping[Identifier, StoredLayer]]
    layer_rows: Attached[LayerRows]
    view: Attached[StackView]
    flags: PassFlags

    # --- [SELECTION]

    def head(self, scene: bpy.types.Scene) -> Outcome[tuple[bpy.types.SceneCompositorEffect, bpy.types.NodeTree]]:
        """Returns the first entry holding an owned stack, with that stack."""
        held = Seq(scene.compositor_effects).try_pick(lambda entry: stacked_by(self.addon, entry.node_group).map(lambda tree: (entry, tree)))
        return held.to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=OWNERSHIP.key))

    def named(self, name: str) -> Outcome[bpy.types.NodeTree]:
        """Returns the owned stack of a node group name."""
        return stacked_by(self.addon, bpy.data.node_groups.get(name)).to_result_with(partial(Fault.of, Reason.ABSENT, bpy.data.node_groups, member=name))

    def selected(self, context: bpy.types.Context) -> Outcome[Selection]:
        """Returns head entry, owned stack, record, and screen selection."""
        held = context_member(context, bpy.types.Scene).bind(self.head).bind(lambda found: self.read(found[1]).map(lambda record: (*found, record)))
        return combined(held, context_member(context, bpy.types.Screen).map(self.view.struct)).map(lambda held, active: Selection(entry=held[0], tree=held[1], record=held[2], active=active.active))

    # --- [CONTENTS]

    def read(self, tree: bpy.types.NodeTree) -> Outcome[LayerStack]:
        """Joins the layer rows with the structure stored on the stack group under each row's key."""
        rows = tuple(self.layer_rows.struct(tree).layers)

        def restacked(stored: Mapping[Identifier, StoredLayer]) -> LayerStack:
            return LayerStack(
                tuple(
                    StackLayer(row.key, row.name, part.source, part.effects, blend=part.blend, visible=row.visible, solo=row.solo, matte=row.matte)
                    for row in rows
                    for part in option.of_optional(stored.get(row.key)).to_list()
                )
            )

        return self.store.read(tree).map(lambda held: restacked(held.default_value({})))

    def written(self, tree: bpy.types.NodeTree, record: LayerStack) -> Outcome[None]:
        """Stores layer structure by key and moves existing native rows without reassigning their keys."""
        desired = {layer.key: layer for layer in record.layers}

        def ordered(_: None) -> Outcome[None]:
            layers = self.layer_rows.struct(tree).layers
            current = tuple(row.key for row in layers)
            missing = desired.keys() - current

            def added(key: Identifier) -> None:
                layers.add().key = key

            seq.iter(layers.remove)(index for index in reversed(range(len(current))) if current[index] not in desired)
            seq.iter(added)(filter(missing.__contains__, desired))
            ordered_items((row.key for row in layers), desired, layers.move)
            return accumulated(write(row, {"name": layer.name, "visible": layer.visible, "solo": layer.solo, "matte": layer.matte}) for row, layer in zip(layers, desired.values())).map(lambda _: None)

        return self.store.write(tree, {key: StoredLayer(layer.source, layer.effects, layer.blend) for key, layer in desired.items()}).bind(ordered)

    def replaced(self, context: bpy.types.Context, held: Selection, record: LayerStack, active: int) -> Outcome[bool]:
        """Writes the stack and the active layer index when either changed, answering whether one did."""
        rebuilt = record != held.record
        selected = active != held.active
        contents = context_member(context, bpy.types.Scene).bind(lambda scene: self.reconciled(scene, held.tree, context, record=Some(record))) if rebuilt else Ok(False)
        return contents.bind(
            lambda _: context_member(context, bpy.types.Screen).bind(lambda screen: write(self.view.struct(screen), {"active": active})).map(lambda _: None) if selected else Ok(None)
        ).map(lambda _: rebuilt or selected)

    def rewritten[V](self, context: bpy.types.Context, held: Selection, kind: type[V], at: Lens, change: Callable[[V], object], active: int) -> Outcome[bool]:
        """Writes the stack with the `kind` value a lens reaches changed."""
        return at.modify(kind, held.record, change).to_result_with(partial(Fault.of, Reason.ABSENT, TITLE, member=active)).bind(lambda record: self.replaced(context, held, record, active))

    def appended(self, context: bpy.types.Context, held: Selection, entry: Entry) -> Outcome[bool]:
        """Appends an effect entry to the active layer."""
        return self.rewritten(context, held, tuple, effects_lens(held.active), lambda found: (*found, entry), held.active)

    def moved(self, context: bpy.types.Context, origin: int, target: int) -> Outcome[None]:
        """Moves the layer row at one list row to another, then rebuilds the stack."""

        def move(held: Selection) -> Outcome[None]:
            self.layer_rows.struct(held.tree).layers.move(origin, target)
            return context_member(context, bpy.types.Scene).bind(lambda scene: self.reconciled(scene, held.tree, context)).map(lambda _: None)

        return self.selected(context).bind(move)

    def looked(self, scene: bpy.types.Scene, preset: Valued[LayerStack], strength: int, context: bpy.types.Context) -> Outcome[bool]:
        """Applies the look's structure and weighted values to the head stack, creating the stack when absent."""

        def held() -> Outcome[tuple[bpy.types.SceneCompositorEffect, bpy.types.NodeTree]]:
            return self.head(scene).to_option().map(Ok).default_with(lambda: self.made(scene, context).bind(lambda _: self.head(scene)))

        def placed(weighted: Valued[LayerStack], target: tuple[bpy.types.SceneCompositorEffect, bpy.types.NodeTree]) -> Outcome[bool]:
            entry, tree = target
            values = weighted.captured.map(valued).default_value({})

            def updated(current: LayerStack) -> Outcome[bool]:
                changed = current != weighted.structure
                structure = self.reconciled(scene, tree, context, record=Some(weighted.structure)) if changed else Ok(False)
                return structure.bind(lambda _: defaulted(self.addon, entry, values=values, keep=FRAME_KEYS)).map(lambda wrote: changed or wrote)

            return self.read(tree).bind(updated)

        return self.weighted(preset, strength).bind(lambda desired: held().bind(lambda target: placed(desired, target)))

    def weighted(self, preset: Valued[LayerStack], strength: int, /) -> Outcome[Valued[LayerStack]]:
        """Scales the authored mix of each blendable effect by the look's strength in percent."""
        values = preset.rebased("").map(valued).default_value({})

        def adjusted(place: Identifier, entry: Entry) -> Outcome[tuple[tuple[Identifier, Value], ...]]:
            key = item_key(place, Entry.blend, OPACITY.key)
            return self.rows.offering(type(entry.record)).bind(
                lambda row: Ok(()) if row.mix is Mix.REPLACE else typed(float, key, values.get(key, OPACITY.default_value)).map(lambda mix: ((key, mix * strength / 100),))
            )

        return accumulated(adjusted(place, entry) for layer in preset.structure.layers for place, entry in zip(layer.places, layer.effects)).map(
            lambda weights: msgspec.structs.replace(preset, prefix="", values=snapshot(dict(values) | dict(itertools.chain.from_iterable(weights))))
        )

    def applied(self, context: bpy.types.Context, value: Valued[LayerStack] | Valued[StackLayer] | Valued[Entry]) -> Outcome[bool]:
        """Applies a stack, layer, or effect preset over the selection, then restores captured input values."""

        def valued_restore(prefix: Identifier, *, changed: bool) -> Outcome[bool]:
            return self.selected(context).bind(
                lambda after: value.rebased(prefix).map(lambda values: restored(self.addon, after.entry, values)).default_value(Ok(False)).map(lambda wrote: changed | wrote)
            )

        def edited(held: Selection) -> Outcome[bool]:
            match value.structure:
                case LayerStack() as stack:
                    return self.replaced(context, held, stack, 0).bind(lambda changed: valued_restore("", changed=changed))
                case StackLayer() as layer:
                    return held.layer.bind(
                        lambda prior: self.rewritten(context, held, StackLayer, Lens((LAYERS, held.active)), lambda _: msgspec.structs.replace(layer, key=prior.key), held.active).bind(
                            lambda changed: valued_restore(prior.key, changed=changed)
                        )
                    )
                case Entry() as entry:
                    return held.layer.bind(
                        lambda prior: self.appended(context, held, entry).bind(lambda changed: valued_restore(item_key(prior.key, EFFECTS, len(prior.effects) + 1), changed=changed))
                    )

        return self.selected(context).bind(edited)

    # --- [GRAPHS]

    def graph(self, scene: bpy.types.Scene, record: LayerStack, tree: bpy.types.NodeTree, /, *, files: bool = True, scope: ExitStack | None = None) -> Outcome[NodeGroup]:
        """Plans a scene's stack graph over the live source outputs and current color configuration."""
        return sources(self.addon, scene, record, tree).bind(
            lambda offered: processors.called(PyOpenColorIO.GetCurrentConfig, tree.name).bind(
                lambda config: planned(self.addon, self.rows, self.filtering, self.flags, config, scene, record, offered, tree.session_uid, files=files, scope=scope)
            )
        )

    def reconciled(self, scene: bpy.types.Scene, tree: bpy.types.NodeTree, context: bpy.types.Context, *, record: Option[LayerStack] = NOTHING) -> Outcome[bool]:
        """Enable required passes, reconcile the stack graph, and write frame inputs."""

        def requests(rec: CompositorRecord, name: str) -> Outcome[tuple[PassRequest, ...]]:
            return option.of_optional(rec.requested).map(lambda request: request(name).map(lambda held: (held,))).default_value(Ok(()))

        def requested(layer: StackLayer) -> Outcome[tuple[PassRequest, ...]]:
            match layer.source:
                case RenderPass(layer=name):
                    return Ok((PassRequest(layer=name),))
                case Recombined(layer=name) as source:
                    filtered = self.filtering.bind(lambda filtering: filtering.matched(layer)).map(lambda index: requests(layer.effects[index - 1].record, name))
                    return filtered.default_value(Ok(())).map(lambda extra: (source.requested(self.flags), *extra))
                case Adjustment() | NodeSource():
                    return Ok(())

        def grouped_lights(layer: StackLayer) -> Outcome[StackLayer]:
            match layer.source:
                case Recombined(layer=name, recombination=LightGroups()) as source:
                    return (
                        option
                        .of_optional(scene.view_layers.get(name))
                        .to_result_with(partial(Fault.of, Reason.ABSENT, scene.view_layers, member=name))
                        .bind(
                            lambda held: call_operator(bpy.ops.scene.view_layer_add_used_lightgroups, {}, override=context.temp_override(scene=scene, view_layer=held)).map(
                                lambda _: msgspec.structs.replace(layer, source=source.synced(tuple(held.lightgroups.keys())))
                            )
                        )
                    )
                case _:
                    return Ok(layer)

        def framed(camera: CameraFrame, /, *, changed: bool) -> Outcome[bool]:
            return accumulated(entered(self.addon, entry, camera.values) for entry in scene.compositor_effects if entry.node_group == tree).map(lambda writes: changed or any(writes))

        def built(desired: LayerStack, layers: tuple[StackLayer, ...]) -> Outcome[bool]:
            stacked = LayerStack(layers)
            with ExitStack() as rollback:
                return commit(
                    accumulated(map(requested, layers))
                    .bind(lambda wanted: enable_passes(scene, itertools.chain.from_iterable(wanted), scope=rollback))
                    .bind(lambda _: self.graph(scene, stacked, tree, scope=rollback))
                    .bind(
                        lambda group: CameraFrame.of(self.addon, scene).bind(
                            lambda camera: reconcile_tree(group, tree, self.addon.manifest.id, scope=rollback).bind(lambda changed: framed(camera, changed=changed))
                        )
                    )
                    .bind(lambda changed: self.written(tree, stacked).map(lambda _: True) if record.is_some() or desired != stacked else Ok(changed)),
                    rollback,
                )

        desired = record.map(Ok).default_with(lambda: self.read(tree))
        return desired.bind(lambda held: accumulated(map(grouped_lights, held.layers)).bind(partial(built, held)))

    def refreshed(self) -> Outcome[Option[str]]:
        """Reconciles each scene stack, naming the undo step when any changed."""
        return accumulated(
            self.reconciled(scene, tree, bpy.context)
            for scene in bpy.data.scenes
            if scene.session_uid not in EXECUTING[self.addon]
            for tree in dict.fromkeys(tree for entry in scene.compositor_effects for tree in stacked_by(self.addon, entry.node_group).to_list())
        ).map(lambda changed: Some(f"Refresh {TITLE}s") if any(changed) else NOTHING)

    # --- [STACKS]

    @property
    def input_store(self) -> RecordProperty[Snapshot]:
        """Stores detached input values on their stack group."""
        return RecordProperty.of(self.addon.manifest.id, item_key(OWNERSHIP.key, "inputs"), msgspec.msgpack.Decoder(Snapshot))

    def values(self, tree: bpy.types.NodeTree, /) -> Outcome[Option[Snapshot]]:
        """Reads an attached stack's live inputs, or the inputs retained by a detached stack."""
        origin = OWNERSHIP.tag(self.addon.manifest.id, tree).bind(lambda mark: option.of_optional(try_downcast(bpy.types.Scene, mark.source)))
        attached = (entry for scene in origin.to_list() for entry in scene.compositor_effects if entry.node_group == tree)
        return option.of_optional(next(attached, None)).map(lambda entry: captured(self.addon, entry).map(Some)).default_with(lambda: self.input_store.read(tree))

    def switched(self, scene: bpy.types.Scene, tree: bpy.types.NodeTree, context: bpy.types.Context) -> Outcome[None]:
        """Switches the head entry to a scene-owned stack, retaining each stack's inputs."""
        with ExitStack() as rollback:

            def placed(group: bpy.types.NodeTree) -> Outcome[None]:
                def swapped(held: tuple[bpy.types.SceneCompositorEffect, bpy.types.NodeTree]) -> Outcome[bpy.types.SceneCompositorEffect]:
                    entry, prior = held
                    if prior == group:
                        return Ok(entry)

                    def replace(values: Snapshot) -> Outcome[bpy.types.SceneCompositorEffect]:
                        def revert() -> None:
                            self.addon.log.faults(write(entry, {"node_group": prior}).bind(lambda _: restored(self.addon, entry, values)))

                        rollback.callback(revert)
                        return self.input_store.write(prior, values).bind(lambda _: write(entry, {"node_group": group})).bind(lambda _: restore(entry))

                    return captured(self.addon, entry).bind(replace)

                def restore(entry: bpy.types.SceneCompositorEffect) -> Outcome[bpy.types.SceneCompositorEffect]:
                    return self.input_store.read(group).bind(lambda values: values.map(partial(restored, self.addon, entry)).default_value(Ok(False))).map(lambda _: entry)

                selection = context_member(context, bpy.types.Screen).to_option().map(self.view.struct)
                entry = self.head(scene).to_option().map(swapped).default_with(lambda: add_effect(scene, group, name=TITLE, index=0, scope=rollback).bind(restore))
                return (
                    entry
                    .bind(lambda active: scoped_head(scene, active, rollback))
                    .bind(lambda _: self.reconciled(scene, group, context))
                    .bind(
                        lambda _: selection.map(lambda view: write(view, {"active": min(view.active, max(0, len(self.layer_rows.struct(group).layers) - 1))}).map(lambda _: None)).default_value(
                            Ok(None)
                        )
                    )
                )

            group = Ok(tree) if OWNERSHIP.tag(self.addon.manifest.id, tree).map(lambda mark: mark.source) == Some(scene) else self.copied(rollback, scene, tree)
            return commit(group.bind(placed), rollback)

    def copied(self, scope: ExitStack, scene: bpy.types.Scene, tree: bpy.types.NodeTree, /) -> Outcome[bpy.types.CompositorNodeTree]:
        """Copies the stack and its authored inputs to a scene-owned group in the caller's scope."""

        def owned_copy(values: Option[Snapshot]) -> Outcome[bpy.types.CompositorNodeTree]:
            def stored(copy: bpy.types.CompositorNodeTree) -> Outcome[bpy.types.CompositorNodeTree]:
                return values.map(partial(self.input_store.write, copy)).default_value(Ok(None)).map(lambda _: copy)

            return typed(bpy.types.CompositorNodeTree, tree, tree.copy()).bind(lambda copy: OWNERSHIP.adopt(self.addon.manifest.id, copy, source=scene, scope=scope, fill=stored))

        return self.values(tree).bind(owned_copy)

    def made(self, scene: bpy.types.Scene, context: bpy.types.Context) -> Outcome[bpy.types.CompositorNodeTree]:
        """Creates an empty stack and places it in the head entry."""
        return OWNERSHIP.acquire(
            self.addon.manifest.id,
            partial(new_group, bpy.types.CompositorNodeTree, TITLE),
            fill=lambda group: self.store.write(group, {}).bind(lambda _: self.switched(scene, group, context)).map(lambda _: group),
            source=scene,
        )


class LayerStacks(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Registers scene compositor layer stacks and binds their persistent storage."""

    rows: SceneEffects
    filtering: Option[TermFiltering] = NOTHING

    @cached_property
    def refresh(self) -> Resource[Callable[[], None]]:
        """Deferred reconciliation of editable stacks for the registered extension."""
        return Resource[Callable[[], None]](made=lambda addon: addon.scheduler.deferred(lambda: self.bound(addon).bind(LayerStackService.refreshed)))

    @cached_property
    def layered(self) -> Attachment[LayerRows]:
        """Layer names, flags, and order stored on the stack group."""
        return Attachment(key=f"{OWNERSHIP.key}_layers", form=LayerRows, owner=bpy.types.NodeTree, update=lambda addon: nullcontext(lambda _owner, _context: self.refresh[addon]()))

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Native attachments and the scene execution scope shared with rendering."""
        return self.rows, self.refresh, VIEW, self.layered, EXECUTING

    @cached_property
    def decoder(self) -> msgspec.msgpack.Decoder[Mapping[Identifier, StoredLayer]]:
        """Decoder for layer keys and the registered effect records."""
        return msgspec.msgpack.Decoder(GenericAlias(Mapping, (Identifier, GenericAlias(StoredLayer, (self.rows.form,)))))

    def bound(self, addon: Addon) -> Outcome[LayerStackService]:
        """Binds the layer records, native rows, and screen selection."""
        return combined(self.layered.bound(addon), VIEW.bound(addon)).map(
            lambda layer_rows, view: LayerStackService(
                addon=addon, rows=self.rows, filtering=self.filtering, store=RecordProperty.of(addon.manifest.id, OWNERSHIP.key, self.decoder), layer_rows=layer_rows, view=view, flags=PassFlags.of()
            )
        )

    def declarations(self, addon: Addon) -> Declarations:
        """Registers stack ownership and subscribes reconciliation to native changes."""

        def schedule() -> Outcome[None]:
            self.refresh[addon]()
            return Ok(None)

        watched = ((bpy.types.RenderSettings, "film_transparent"), (bpy.types.ViewLayer, "name"), (bpy.types.ViewLayer, "use"), (bpy.types.Object, "lightgroup"), (bpy.types.World, "lightgroup"))
        return (
            OWNERSHIP,
            Handler(bpy.app.handlers.load_post, schedule),
            *(Subscription(owner, (prop.identifier,), schedule) for owner, prop in FRAMING.reads),
            *(Subscription(owner, (name,), schedule) for owner, name in watched),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def scoped_head(scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, scope: ExitStack, /) -> Outcome[bool]:
    scope.callback(move_effect, scene, entry, scene.compositor_effects.find(entry.name))
    return move_effect(scene, entry, 0)


def stacked_by(addon: Addon, tree: bpy.types.NodeTree | None, /) -> Option[bpy.types.NodeTree]:
    """Returns a node group when it holds the stack ownership mark."""
    return option.of_optional(tree).filter(lambda group: OWNERSHIP.tag(addon.manifest.id, group).is_some())


def nested_tree(addon: Addon, tree: bpy.types.NodeTree, layer: StackLayer) -> Option[bpy.types.NodeTree]:
    """Returns the owned stack of a layer's source group node."""
    match KeyedTree.of(tree, addon.manifest.id).nodes.get(layer.node):
        case bpy.types.CompositorNodeGroup(node_tree=inner):
            return stacked_by(addon, inner)
        case _:
            return NOTHING


def sources(addon: Addon, scene: bpy.types.Scene, record: LayerStack, tree: bpy.types.NodeTree) -> Outcome[dict[Identifier, OutputPorts]]:
    """Reads matching Render Layers and owned node outputs before planning a stack."""
    live = KeyedTree.of(tree, addon.manifest.id).nodes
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LayerRow", "LayerRows", "LayerStackService", "LayerStacks", "Selection", "StackView", "stacked_by"]
