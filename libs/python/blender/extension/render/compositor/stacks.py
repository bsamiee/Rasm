"""Persistent layer stacks bound to Blender scenes, node groups, and screens."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import partial
import itertools
from typing import Annotated, Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import Seq, seq
import msgspec
import PyOpenColorIO

from rasm.imaging.color import processors
from rasm.imaging.geometry.frames import Raster
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason, typed
from rasm.records.fields import amended, Lens

from ...commands.native import called
from ...data.ids.ownership import retained, Saved
from ...data.lifecycle.identity import Identity, Key
from ...data.rna.descriptors import Value, written
from ...data.rna.paths import PropertyRows, root_in, rooted
from ...data.rna.snapshots import assigned, Snapshot
from ...nodes.addressing import owned
from ...nodes.interface import item_key
from ...nodes.items import ordered_items
from ...nodes.layout import arrange_tree
from ...nodes.reconcile import NodeGroup, reconciled
from ...nodes.sockets import new_group
from ...settings.attachments import Attached
from ...settings.storage import Stored
from ..layers.passes import PassFlags, PassRequest, required
from ..layers.recombination import LightGroups, Recombined
from .catalog import OfferedEffects
from .effects import CompositorEffect, CompositorRecord, Entry, Mix
from .entries import added_entry, relocated
from .inputs import CameraFrame, captured, defaulted, entered, FRAME, restored, snapshot, valued
from .layers import Adjustment, EFFECTS, effects_lens, LAYERS, LayerStack, NodeSource, OWNERSHIP, RenderPass, StackLayer, StoredLayer, TITLE
from .masks import OPACITY
from .recipes import Valued
from .stack_graph import planned, TermFiltering
from .stack_sources import sources

type StageTarget = tuple[tuple[bpy.types.CompositorNodeGroup, ...], CompositorEffect, Entry, Mapping[tuple[bpy.types.CompositorNodeGroup, ...], tuple[Key, ...]]]

FRAME_KEYS: Final = frozenset(socket.key for socket in FRAME)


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

    key: Annotated[str, bpy.props.StringProperty(name="Key", description="Layer key its inputs and nodes sit under", options={"HIDDEN"})]
    visible: Annotated[bool, bpy.props.BoolProperty(name="Visible", description="Composite layer", default=True, options=set())]
    solo: Annotated[bool, bpy.props.BoolProperty(name="Solo", description="Composite soloed layers alone", options=set())]
    matte: Annotated[bool, bpy.props.BoolProperty(name="Matte", description="Track the layer beneath as this layer's matte", options=set())]


class LayerRows(bpy.types.PropertyGroup):
    """Layer rows of one stack, bottom first."""

    layers: Annotated[PropertyRows[LayerRow], bpy.props.CollectionProperty(type=LayerRow, name="Layers", description="Layers bottom first")]


class StackView(bpy.types.PropertyGroup):
    """Screen's active layer index, bottom-first layer order."""

    active: Annotated[int, bpy.props.IntProperty(name="Active Layer", description="Bottom-first index of the edited layer", min=0)]


class LayerStackService(msgspec.Struct, frozen=True, kw_only=True):
    """Layer stacks bound to one extension: offered effects, optional term filter, stored layer map, layer rows, view attachment, and pass flags."""

    # --- [STATE]

    identity: Identity
    rows: OfferedEffects
    filtering: Option[TermFiltering]
    store: Stored[Mapping[Key, StoredLayer]]
    layer_rows: Attached[LayerRows]
    view: Attached[StackView]
    flags: PassFlags

    # --- [SELECTION]

    def head(self, scene: bpy.types.Scene) -> Outcome[tuple[bpy.types.SceneCompositorEffect, bpy.types.NodeTree]]:
        """Returns the first entry holding an owned stack, with that stack."""
        held = Seq(scene.compositor_effects).try_pick(lambda entry: stacked_by(self.identity, entry.node_group).map(lambda tree: (entry, tree)))
        return held.to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=OWNERSHIP.key))

    def named(self, name: str) -> Outcome[bpy.types.NodeTree]:
        """Returns the owned stack of a node group name."""
        return stacked_by(self.identity, bpy.data.node_groups.get(name)).to_result_with(partial(Fault.of, Reason.ABSENT, bpy.data.node_groups, member=name))

    def selected(self, context: bpy.types.Context) -> Outcome[Selection]:
        """Returns head entry, owned stack, record, and screen selection."""
        held = rooted(bpy.types.Scene, context).bind(self.head).bind(lambda found: self.read(found[1]).map(lambda record: (*found, record)))
        return combined(lambda held, active: Selection(entry=held[0], tree=held[1], record=held[2], active=active.active), held, rooted(bpy.types.Screen, context).map(self.view.struct))

    # --- [VALUES]

    def read(self, tree: bpy.types.NodeTree) -> Outcome[LayerStack]:
        """Joins the layer rows with the structure stored on the stack group under each row's key."""
        rows = tuple(self.layer_rows.struct(tree).layers)

        def restacked(stored: Mapping[Key, StoredLayer]) -> LayerStack:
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

            def added(key: Key) -> None:
                layers.add().key = key

            seq.iter(layers.remove)(index for index in reversed(range(len(current))) if current[index] not in desired)
            seq.iter(added)(filter(missing.__contains__, desired))
            ordered_items((row.key for row in layers), desired, layers.move)
            return accumulated(assigned(row, {("name",): layer.name, ("visible",): layer.visible, ("solo",): layer.solo, ("matte",): layer.matte}) for row, layer in zip(layers, desired.values())).map(
                lambda _: None
            )

        return self.store.write(tree, {key: StoredLayer(layer.source, layer.effects, layer.blend) for key, layer in desired.items()}).bind(ordered)

    def replaced(self, context: bpy.types.Context, held: Selection, record: LayerStack, active: int) -> Outcome[bool]:
        """Writes the stack and the active layer index when either changed, answering whether one did."""
        rebuilt = record != held.record
        selected = active != held.active
        contents = rooted(bpy.types.Scene, context).bind(lambda scene: self.reconciled(scene, held.tree, context, record=Some(record))) if rebuilt else Ok(False)
        return contents.bind(lambda _: rooted(bpy.types.Screen, context).bind(lambda screen: written(self.view.struct(screen), ("active",), active)).map(lambda _: None) if selected else Ok(None)).map(
            lambda _: rebuilt or selected
        )

    def rewritten[V](self, context: bpy.types.Context, held: Selection, kind: type[V], at: Lens, change: Callable[[V], object], active: int) -> Outcome[bool]:
        """Writes the stack with the `kind` value a lens reaches changed."""
        return amended(kind, held.record, at, change).to_result_with(partial(Fault.of, Reason.ABSENT, TITLE, member=active)).bind(lambda record: self.replaced(context, held, record, active))

    def appended(self, context: bpy.types.Context, held: Selection, entry: Entry) -> Outcome[bool]:
        """Appends an effect entry to the active layer."""
        return self.rewritten(context, held, tuple, effects_lens(held.active), lambda found: (*found, entry), held.active)

    def moved(self, context: bpy.types.Context, origin: int, target: int) -> Outcome[None]:
        """Moves the layer row at one list row to another, then rebuilds the stack."""

        def move(held: Selection) -> Outcome[None]:
            self.layer_rows.struct(held.tree).layers.move(origin, target)
            return rooted(bpy.types.Scene, context).bind(lambda scene: self.reconciled(scene, held.tree, context)).map(lambda _: None)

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
                return structure.bind(lambda _: defaulted(self.identity, entry, values=values, keep=FRAME_KEYS)).map(lambda wrote: changed or wrote)

            return self.read(tree).bind(updated)

        return self.weighted(preset, strength).bind(lambda desired: held().bind(lambda target: placed(desired, target)))

    def weighted(self, preset: Valued[LayerStack], strength: int, /) -> Outcome[Valued[LayerStack]]:
        """Scales the authored mix of each blendable effect by the look's strength in percent."""
        values = preset.rebased("").map(valued).default_value({})

        def adjusted(place: Key, entry: Entry) -> Outcome[tuple[tuple[Key, Value], ...]]:
            key = item_key(place, Entry.blend, OPACITY.key)
            return self.rows.offering(type(entry.record)).bind(
                lambda row: Ok(()) if row.mix is Mix.REPLACE else typed(float, key, values.get(key, OPACITY.default_value)).map(lambda mix: ((key, mix * strength / 100),))
            )

        return accumulated(adjusted(place, entry) for layer in preset.structure.layers for place, entry in zip(layer.places, layer.effects)).map(
            lambda weights: msgspec.structs.replace(preset, prefix="", values=snapshot(dict(values) | dict(itertools.chain.from_iterable(weights))))
        )

    def previewed(self, scope: ExitStack, source: bpy.types.Scene, target: bpy.types.Scene, preset: Valued[LayerStack], rasters: Option[tuple[Raster, Raster]], /, *, lead: bool) -> Outcome[None]:
        """Stages an image-driven copy of the full layer stack before the target's effects and scopes its data-blocks."""
        record = preset.structure
        missing = tuple(layer.name for layer in record.layers if isinstance(layer.source, RenderPass | Recombined))

        def frame(native: CameraFrame) -> CameraFrame:
            def framed(raster: tuple[Raster, Raster]) -> CameraFrame:
                data, camera = raster
                height, width = data.shape
                bounds = data.bounds
                camera_span = camera.bounds.right - camera.bounds.left
                data_span = bounds.right - bounds.left
                return msgspec.structs.replace(native, aspect=(data_span / width) / ((bounds.top - bounds.bottom) / height), scale=camera_span / data_span)

            return rasters.map(framed).default_value(native)

        def placed(tree: bpy.types.NodeTree) -> Outcome[None]:
            return (
                self
                .written(tree, record)
                .bind(lambda _: self.graph(target, record, tree, files=False))
                .bind(lambda desired: reconciled(desired, tree, self.identity))
                .bind(lambda _: added_entry(scope, target, tree, at=Some(int(lead))))
                .bind(
                    lambda entry: (
                        preset
                        .rebased("")
                        .map(lambda values: restored(self.identity, entry, values))
                        .default_value(Ok(False))
                        .bind(lambda _: CameraFrame.of(self.identity, source).map(frame).bind(lambda values: entered(self.identity, entry, values.values)))
                    )
                )
                .map(lambda _: None)
            )

        return (
            Error(Fault.of(Reason.ABSENT, source, member=f"preview render passes for {', '.join(missing)}"))
            if missing
            else new_group(bpy.types.CompositorNodeTree, TITLE)
            .bind(lambda tree: msgspec.structs.replace(OWNERSHIP, saved=Saved.NEVER).owned(self.identity, tree, scope=Some(scope), of=Some(target)))
            .bind(placed)
        )

    def applied(self, context: bpy.types.Context, value: Valued[LayerStack] | Valued[StackLayer] | Valued[Entry]) -> Outcome[bool]:
        """Applies a stack, layer, or effect preset over the selection, then restores captured input values."""

        def valued_restore(prefix: Key, *, changed: bool) -> Outcome[bool]:
            return self.selected(context).bind(
                lambda after: value.rebased(prefix).map(lambda values: restored(self.identity, after.entry, values)).default_value(Ok(False)).map(lambda wrote: changed | wrote)
            )

        def edited(held: Selection) -> Outcome[bool]:
            match value.structure:
                case LayerStack() as stack:
                    return self.replaced(context, held, stack, 0).bind(lambda changed: valued_restore("", changed=changed))
                case StackLayer() as layer:
                    return held.layer.bind(
                        lambda prior: self.rewritten(context, held, StackLayer, (LAYERS, held.active), lambda _: msgspec.structs.replace(layer, key=prior.key), held.active).bind(
                            lambda changed: valued_restore(prior.key, changed=changed)
                        )
                    )
                case Entry() as entry:
                    return held.layer.bind(
                        lambda prior: self.appended(context, held, entry).bind(lambda changed: valued_restore(item_key(prior.key, EFFECTS, len(prior.effects) + 1), changed=changed))
                    )

        return self.selected(context).bind(edited)

    # --- [GRAPHS]

    def graph(self, scene: bpy.types.Scene, record: LayerStack, tree: bpy.types.NodeTree, /, *, files: bool = True, scope: Option[ExitStack] = NOTHING) -> Outcome[NodeGroup]:
        """Plans a scene's stack graph over the live source outputs and current color configuration."""
        return sources(self.identity, scene, record, tree).bind(
            lambda offered: processors.called(PyOpenColorIO.GetCurrentConfig, tree.name).bind(
                lambda config: planned(self.identity, self.rows, self.filtering, self.flags, config, scene, record, offered, tree.session_uid, files=files, scope=scope)
            )
        )

    def stages(self, tree: bpy.types.NodeTree) -> Outcome[tuple[StageTarget, ...]]:
        """Reads CPU targets in layer and effect execution order, retaining each native group instance path."""
        groups = {key: node for key, node in owned(tree, self.identity).items() if isinstance(node, bpy.types.CompositorNodeGroup)}

        def targets(layer: StackLayer) -> Outcome[tuple[StageTarget, ...]]:
            source = option.of_optional(groups.get(layer.node)).bind(lambda node: stacked_by(self.identity, node.node_tree).map(lambda inner: (node, inner)))
            nested = source.map(
                lambda held: self.stages(held[1]).map(
                    lambda found: tuple[StageTarget, ...](((held[0], *path), row, entry, {(held[0], *owner): keys for owner, keys in gates.items()}) for path, row, entry, gates in found)
                )
            ).default_value(Ok(()))
            entries = accumulated(self.rows.offering(type(entry.record)).map(lambda row: (prefix, row, entry)) for prefix, entry in zip(layer.places, layer.effects)).map(
                lambda found: tuple[StageTarget, ...](
                    ((groups[prefix],), row, entry, {(): (item_key(layer.key, EFFECTS), prefix)})
                    for prefix, row, entry in sorted(found, key=lambda held: self.rows.rank(held[1]))
                    if entry.record.has_preparation
                )
            )
            return combined(lambda nested_targets, entry_targets: (*nested_targets, *entry_targets), nested, entries)

        return self.read(tree).bind(lambda record: accumulated(map(targets, record.layers))).map(lambda layers: tuple(itertools.chain.from_iterable(layers)))

    def reconciled(self, scene: bpy.types.Scene, tree: bpy.types.NodeTree, context: bpy.types.Context, *, record: Option[LayerStack] = NOTHING) -> Outcome[bool]:
        """Enables required passes, reconciles the stack graph, arranges changed nodes directly during reconcile, and writes frame inputs."""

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
                            lambda held: called(bpy.ops.scene.view_layer_add_used_lightgroups, {}, override=Some(context.temp_override(scene=scene, view_layer=held))).map(
                                lambda _: msgspec.structs.replace(layer, source=source.synced(tuple(held.lightgroups.keys())))
                            )
                        )
                    )
                case _:
                    return Ok(layer)

        def framed(state: tuple[bool, CameraFrame], /) -> Outcome[bool]:
            changed, camera = state
            return (arrange_tree(tree, self.identity) if changed else Ok(False)).bind(
                lambda _: accumulated(entered(self.identity, entry, camera.values) for entry in scene.compositor_effects if entry.node_group == tree).map(lambda writes: changed or any(writes))
            )

        def built(desired: LayerStack, layers: tuple[StackLayer, ...]) -> Outcome[bool]:
            stacked = LayerStack(layers)
            with ExitStack() as rollback:
                return retained(
                    accumulated(map(requested, layers))
                    .bind(lambda wanted: required(scene, context, tuple(itertools.chain.from_iterable(wanted)), scope=Some(rollback)))
                    .bind(lambda _: self.graph(scene, stacked, tree, scope=Some(rollback)))
                    .bind(
                        lambda group: CameraFrame.of(self.identity, scene).bind(
                            lambda camera: reconciled(group, tree, self.identity, scope=Some(rollback)).bind(lambda changed: framed((changed, camera)))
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
            for tree in dict.fromkeys(tree for entry in scene.compositor_effects for tree in stacked_by(self.identity, entry.node_group).to_list())
        ).map(lambda changed: Some(f"Refresh {TITLE}s") if any(changed) else NOTHING)

    # --- [STACKS]

    @property
    def input_store(self) -> Stored[Snapshot]:
        """Stores detached input values on their stack group."""
        return Stored.keyed(self.identity, item_key(OWNERSHIP.key, "inputs"), msgspec.msgpack.Decoder(Snapshot))

    def values(self, tree: bpy.types.NodeTree, /) -> Outcome[Option[Snapshot]]:
        """Reads an attached stack's live inputs, or the inputs retained by a detached stack."""
        origin = OWNERSHIP.marked(self.identity, tree).bind(lambda mark: mark.of).bind(lambda owner: option.of_optional(try_downcast(bpy.types.Scene, owner)))
        attached = (entry for scene in origin.to_list() for entry in scene.compositor_effects if entry.node_group == tree)
        return option.of_optional(next(attached, None)).map(lambda entry: captured(self.identity, entry).map(Some)).default_with(lambda: self.input_store.read(tree))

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
                            self.identity.telemetry.faulted(written(entry, ("node_group",), prior).bind(lambda _: restored(self.identity, entry, values)))

                        rollback.callback(revert)
                        return self.input_store.write(prior, values).bind(lambda _: written(entry, ("node_group",), group)).bind(lambda _: restore(entry))

                    return captured(self.identity, entry).bind(replace)

                def restore(entry: bpy.types.SceneCompositorEffect) -> Outcome[bpy.types.SceneCompositorEffect]:
                    return self.input_store.read(group).bind(lambda values: values.map(partial(restored, self.identity, entry)).default_value(Ok(False))).map(lambda _: entry)

                selection = root_in(bpy.types.Screen, context).map(self.view.struct)
                entry = self.head(scene).to_option().map(swapped).default_with(lambda: added_entry(rollback, scene, group, name=Some(TITLE), at=Some(0)).bind(restore))
                return (
                    entry
                    .bind(lambda active: scoped_head(scene, active, rollback))
                    .bind(lambda _: self.reconciled(scene, group, context))
                    .bind(
                        lambda _: selection.map(lambda view: written(view, ("active",), min(view.active, max(0, len(self.layer_rows.struct(group).layers) - 1))).map(lambda _: None)).default_value(
                            Ok(None)
                        )
                    )
                )

            group = Ok(tree) if OWNERSHIP.marked(self.identity, tree).bind(lambda mark: mark.of) == Some(scene) else self.copied(rollback, scene, tree)
            return retained(group.bind(placed), rollback)

    def copied(self, scope: ExitStack, scene: bpy.types.Scene, tree: bpy.types.NodeTree, /) -> Outcome[bpy.types.CompositorNodeTree]:
        """Copies the stack and its authored inputs to a scene-owned group in the caller's scope."""

        def owned_copy(values: Option[Snapshot]) -> Outcome[bpy.types.CompositorNodeTree]:
            def stored(copy: bpy.types.CompositorNodeTree) -> Outcome[bpy.types.CompositorNodeTree]:
                return values.map(partial(self.input_store.write, copy)).default_value(Ok(None)).map(lambda _: copy)

            return typed(bpy.types.CompositorNodeTree, tree, tree.copy()).bind(lambda copy: OWNERSHIP.owned(self.identity, copy, of=Some(scene), scope=Some(scope), filled=stored))

        return self.values(tree).bind(owned_copy)

    def made(self, scene: bpy.types.Scene, context: bpy.types.Context) -> Outcome[bpy.types.CompositorNodeTree]:
        """Creates an empty stack and places it in the head entry."""
        return OWNERSHIP.made(
            self.identity,
            partial(new_group, bpy.types.CompositorNodeTree, TITLE),
            filled=lambda group: self.store.write(group, {}).bind(lambda _: self.switched(scene, group, context)).map(lambda _: group),
            of=Some(scene),
        )


def scoped_head(scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, scope: ExitStack, /) -> Outcome[bool]:
    scope.callback(relocated, scene, entry, scene.compositor_effects.find(entry.name))
    return relocated(scene, entry, 0)


def stacked_by(identity: Identity, tree: bpy.types.NodeTree | None, /) -> Option[bpy.types.NodeTree]:
    """Returns a node group when it holds the stack ownership mark."""
    return option.of_optional(tree).filter(lambda group: OWNERSHIP.marked(identity, group).is_some())


def nested_tree(identity: Identity, tree: bpy.types.NodeTree, layer: StackLayer) -> Option[bpy.types.NodeTree]:
    """Returns the owned stack of a layer's source group node."""
    match owned(tree, identity).get(layer.node):
        case bpy.types.CompositorNodeGroup(node_tree=inner):
            return stacked_by(identity, inner)
        case _:
            return NOTHING


__all__ = ["LayerRow", "LayerRows", "LayerStackService", "Selection", "StackView", "StageTarget", "nested_tree", "stacked_by"]
