"""Layer stacks held in scene compositor entries: the stack service selecting, reading, editing, and persisting each stack with its input values, and the node group it plans with every layer and composite filed to one multilayer data frame."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import partial, reduce
import itertools
from typing import Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import Block, seq
import msgspec
import PyOpenColorIO

from rasm.imaging.color import processors
from rasm.imaging.geometry.frames import Raster
from rasm.records import accumulated, amended, combined, Fault, joined, Lens, Outcome, paired, Reason, typed
from rasm.rendering.outputs import Output

from ...commands.operators import called
from ...data._ids.ownership import retained, Saved
from ...data._ids.store import IdName
from ...data._lifecycle.identity import Identity, Key
from ...data._rna.descriptors import Value, written
from ...data._rna.paths import root_in, rooted, subclass
from ...data._rna.snapshots import assigned, Snapshot
from ...nodes import functions
from ...nodes._addressing import owned
from ...nodes._desired import FrameNode, Graph, INPUTS, item_key, Members
from ...nodes._graphs import Expr, group_input, math, switched
from ...nodes._interfaces import Interface, InterfacePanel
from ...nodes._trees import DATA_TYPES, new_group, ordered_items
from ...nodes.changes import NodeGroup, reconciled
from ...nodes.functions import lowered
from ...settings._attachments import Attached, Stored
from .._outputs.formats import FileItem, FileItems, OutputFormat
from .._outputs.paths import Pathed
from .._view_layers.passes import PassFlags, PassRequest, required
from .._view_layers.sources import lobe_group
from .colors import COLOR_INPUT, COLOR_RESULT, with_alpha
from .coordinates import FrameSpace
from .effects import CompositorEffect, CompositorRecord, Entry, Mix, Prepared, Stage
from .entries import added_entry, relocated
from .inputs import CameraFrame, defaulted, entered, FRAME, FRAME_ASPECT, FRAME_SCALE, restored, snapshot, valued
from .layers import Adjustment, AFFINE, COMPOSITE_PART, EFFECTS, LayerRows, LAYERS, LayerStack, NodeSource, OWNERSHIP, RenderPass, stack_file, StackLayer, StackView, StoredLayer, TermFiltering, TITLE
from .masks import Blend, coverage, KEY, luminance_group, matte, mixed_back, MODE, OPACITY, relayed, TRACK_MATTE
from .offered import OfferedEffects
from .recipes import Valued
from .recombination import LightGroups, Recombined

# --- [TYPES] ----------------------------------------------------------------------------

type StageTarget = tuple[
    tuple[bpy.types.CompositorNodeGroup, ...], CompositorEffect, Entry, Callable[[Stage], Outcome[Option[Prepared]]], Mapping[tuple[bpy.types.CompositorNodeGroup, ...], tuple[Key, ...]]
]

# --- [CONSTANTS] ------------------------------------------------------------------------

_AFFINE: Final[Key] = "affine"
_FRAME_KEYS: Final = frozenset(socket.key for socket in FRAME)

# --- [MODELS] ---------------------------------------------------------------------------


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


class _Unit(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One layer of a planned group: its weighted content, its composite while shown, its file parts, and its interface panel."""

    content: Expr
    composite: Option[Expr]
    parts: tuple[tuple[str, Expr], ...]
    panel: InterfacePanel


# --- [SERVICES] -------------------------------------------------------------------------


class LayerStackService(msgspec.Struct, frozen=True, kw_only=True):
    """Layer stacks bound to one extension: the offered effects and term filter while one is declared, the store of each layer's structure by key, the layer rows owning each layer's name, flags, and order, the view attachment, and pass flags."""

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
        held = Block.of_seq(scene.compositor_effects).choose(lambda entry: stacked_by(self.identity, entry.node_group).map(lambda tree: (entry, tree))).try_head()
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
        """Joins the layer rows, which own each layer's name, flags, and order, with the structure the group stores under each row's key, an empty stack before the first store."""
        rows = tuple(self.layer_rows.struct(tree).layers)

        def restacked(stored: Mapping[Key, StoredLayer]) -> LayerStack:
            return LayerStack(
                layers=tuple(
                    StackLayer(key=row.key, name=row.name, visible=row.visible, solo=row.solo, matte=row.matte, source=part.source, effects=part.effects, blend=part.blend)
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

        return self.store.write(tree, {key: StoredLayer(source=layer.source, effects=layer.effects, blend=layer.blend) for key, layer in desired.items()}).bind(ordered)

    def rebuilt(self, scene: bpy.types.Scene, tree: bpy.types.NodeTree, record: LayerStack, context: bpy.types.Context) -> Outcome[None]:
        """Writes the stack, then rebuilds its graph."""
        return self.written(tree, record).bind(lambda _: self.reconciled(scene, tree, context, record=Some(record))).map(lambda _: None)

    def replaced(self, context: bpy.types.Context, held: Selection, record: LayerStack, active: int) -> Outcome[bool]:
        """Writes the stack and the active layer index when either changed, answering whether one did."""
        match record, active:
            case unchanged, index if unchanged == held.record and index == held.active:
                return Ok(False)
            case _:
                rebuilt = rooted(bpy.types.Scene, context).bind(lambda scene: self.rebuilt(scene, held.tree, record, context))
                return paired(rebuilt, rooted(bpy.types.Screen, context).bind(lambda screen: written(self.view.struct(screen), ("active",), active))).map(lambda _: True)

    def rewritten[V](self, context: bpy.types.Context, held: Selection, kind: type[V], at: Lens, change: Callable[[V], object], active: int) -> Outcome[bool]:
        """Writes the stack with the `kind` value a lens reaches changed, answering whether the stack changed."""
        return amended(kind, held.record, at, change).to_result_with(partial(Fault.of, Reason.ABSENT, TITLE, member=active)).bind(lambda record: self.replaced(context, held, record, active))

    def appended(self, context: bpy.types.Context, held: Selection, entry: Entry) -> Outcome[bool]:
        """Appends an effect entry to the active layer, answering whether the stack changed."""
        return self.rewritten(context, held, tuple, (LAYERS, held.active, EFFECTS), lambda found: (*found, entry), held.active)

    def moved(self, context: bpy.types.Context, origin: int, target: int) -> Outcome[None]:
        """Moves the layer row at one list row to another, then rebuilds the stack, its inputs following their layer keys."""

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
            return self.read(tree).bind(
                lambda current: (Ok(False) if current == weighted.structure else self.rebuilt(scene, tree, weighted.structure, context).map(lambda _: True)).bind(
                    lambda changed: defaulted(self.identity, entry, values=values, keep=_FRAME_KEYS).map(lambda wrote: changed | wrote)
                )
            )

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
            config = PyOpenColorIO.GetCurrentConfig()
            return (
                self
                .written(tree, record)
                .bind(lambda _: self.sources(target, record, tree))
                .bind(lambda sources: self.planned(config, target, record, sources, tree.session_uid, files=False))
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
        """Applies a stack, layer, or effect preset over the selection, then the input values it captured at the keys the applied item takes, answering whether anything changed."""

        def valued(prefix: Key, *, changed: bool) -> Outcome[bool]:
            return self.selected(context).bind(
                lambda after: value.rebased(prefix).map(lambda values: restored(self.identity, after.entry, values)).default_value(Ok(False)).map(lambda wrote: changed | wrote)
            )

        def edited(held: Selection) -> Outcome[bool]:
            match value.structure:
                case LayerStack() as stack:
                    return self.replaced(context, held, stack, 0).bind(lambda changed: valued("", changed=changed))
                case StackLayer() as layer:
                    return held.layer.bind(
                        lambda prior: self.rewritten(context, held, StackLayer, (LAYERS, held.active), lambda _: msgspec.structs.replace(layer, key=prior.key), held.active).bind(
                            lambda changed: valued(prior.key, changed=changed)
                        )
                    )
                case Entry() as entry:
                    return held.layer.bind(lambda prior: self.appended(context, held, entry).bind(lambda changed: valued(item_key(prior.key, EFFECTS, len(prior.effects) + 1), changed=changed)))

        return self.selected(context).bind(edited)

    # --- [GRAPHS]

    def stages(self, tree: bpy.types.NodeTree) -> Outcome[tuple[StageTarget, ...]]:
        """Reads CPU targets in layer and effect execution order, retaining each native group instance path."""
        groups = {key: node for key, node in owned(tree, self.identity).items() if isinstance(node, bpy.types.CompositorNodeGroup)}

        def targets(layer: StackLayer) -> Outcome[tuple[StageTarget, ...]]:
            source = option.of_optional(groups.get(layer.node)).bind(lambda node: stacked_by(self.identity, node.node_tree).map(lambda tree: (node, tree)))
            nested = source.map(
                lambda held: self.stages(held[1]).map(
                    lambda found: tuple[StageTarget, ...](
                        ((held[0], *path), row, entry, prepare, dict[tuple[bpy.types.CompositorNodeGroup, ...], tuple[Key, ...]](((held[0], *owner), keys) for owner, keys in gates.items()))
                        for path, row, entry, prepare, gates in found
                    )
                )
            ).default_value(Ok(()))
            entries = accumulated(self.rows.offering(type(entry.record)).map(lambda row: (prefix, row, entry)) for prefix, entry in zip(layer.places, layer.effects)).map(
                lambda found: tuple[StageTarget, ...](
                    ((groups[prefix],), row, entry, prepare, dict[tuple[bpy.types.CompositorNodeGroup, ...], tuple[Key, ...]]((((), (item_key(layer.key, EFFECTS), prefix)),)))
                    for prefix, row, entry in sorted(found, key=lambda held: self.rows.rank(held[1]))
                    for prepare in option.of_optional(entry.record.prepared).to_list()
                )
            )
            return combined(lambda nested, entries: (*nested, *entries), nested, entries)

        return self.read(tree).bind(lambda record: accumulated(map(targets, record.layers))).map(lambda layers: tuple(itertools.chain.from_iterable(layers)))

    def sources(self, scene: bpy.types.Scene, record: LayerStack, tree: bpy.types.NodeTree) -> Outcome[dict[Key, dict[str, str]]]:
        """Reads enabled source outputs from a scratch graph with settings copied from the stack's owned source nodes."""

        def read(scratch: bpy.types.CompositorNodeTree) -> Outcome[dict[Key, dict[str, str]]]:
            with ExitStack() as release:
                release.callback(bpy.data.node_groups.remove, scratch)

                def copied(_: object) -> Outcome[dict[Key, dict[str, str]]]:
                    found = owned(scratch, self.identity)
                    return accumulated(Snapshot.capture(source).bind(lambda snapshot: snapshot.apply(found[key]).outcome) for key, source in owned(tree, self.identity).items() if key in found).map(
                        lambda _: {key: {output.name: output.identifier for output in source.outputs if output.enabled} for key, source in found.items()}
                    )

                return (
                    accumulated(_sourced(layer.key, source, scene) for layer in record.layers for source in (layer.source,) if not isinstance(source, Adjustment))
                    .bind(lambda found: lowered(bpy.types.CompositorNodeTree, *found))
                    .bind(lambda body: reconciled(Graph(kind=bpy.types.CompositorNodeTree, nodes=body.nodes), scratch, self.identity))
                    .bind(copied)
                )

        return new_group(bpy.types.CompositorNodeTree, "Layer Sources").bind(read)

    def reconciled(self, scene: bpy.types.Scene, tree: bpy.types.NodeTree, context: bpy.types.Context, *, record: Option[LayerStack] = NOTHING) -> Outcome[bool]:
        """Enables the passes each source and the effect a term filter matches read, builds the graph, and writes frame inputs, answering whether any changed."""

        def requests(record: CompositorRecord, name: str) -> Outcome[tuple[PassRequest, ...]]:
            return option.of_optional(record.requested).map(lambda request: request(name).map(lambda held: (held,))).default_value(Ok(()))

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

        def built(desired: LayerStack, stacked: LayerStack) -> Outcome[bool]:
            return (
                (Ok(None) if stacked == desired else self.written(tree, stacked))
                .bind(lambda _: accumulated(map(requested, stacked.layers)))
                .bind(lambda wanted: required(scene, context, tuple(itertools.chain.from_iterable(wanted))))
                .bind(lambda _: self.sources(scene, stacked, tree))
                .bind(lambda offered: processors.called(PyOpenColorIO.GetCurrentConfig, tree.name).bind(lambda config: self.planned(config, scene, stacked, offered, tree.session_uid)))
                .bind(lambda group: paired(reconciled(group, tree, self.identity), CameraFrame.of(self.identity, scene)))
                .bind(
                    lambda parts: accumulated(entered(self.identity, entry, parts[1].values) for entry in scene.compositor_effects if entry.node_group == tree).map(
                        lambda wrote: any(wrote) or any(parts[0])
                    )
                )
            )

        desired = record.map(Ok).default_with(lambda: self.read(tree))
        return desired.bind(lambda held: accumulated(map(grouped_lights, held.layers)).bind(lambda layers: built(held, msgspec.structs.replace(held, layers=layers))))

    def planned(self, config: PyOpenColorIO.Config, scene: bpy.types.Scene, record: LayerStack, offered: Mapping[Key, Mapping[str, str]], uid: int, *, files: bool = True) -> Outcome[NodeGroup]:
        """Builds every layer and its matte even when its composite is hidden, each layer reading the composite and coverage of the layers beneath, its nodes in its own frame, every layer and composite filed to one multilayer data frame."""
        shown = frozenset(layer.key for layer, _ in record.composited())
        frame = {socket.key: group_input(socket.key) for socket in FRAME}
        aspect, scale = frame[FRAME_ASPECT.key], frame[FRAME_SCALE.key]
        ramp = Expr(kind=bpy.types.ShaderNodeTexGradient, members={"gradient_type": "LINEAR"}, socket="Color", socket_type=bpy.types.NodeSocketColor)
        canvas = with_alpha(ramp, 0.0, masked=True).keyed("canvas")

        def unit(layer: StackLayer, below: Expr, base: Expr, luminance: NodeGroup, lobe: NodeGroup) -> Outcome[_Unit]:
            layer_key = layer.key

            def outer(*parts: object) -> Expr:
                return group_input(item_key(layer_key, *parts))

            def entering() -> Outcome[Expr]:
                sockets = offered.get(layer.node, {})
                match layer.source:
                    case Adjustment():
                        return Ok(Expr(kind=bpy.types.NodeReroute, inputs=(("Input", base),), socket="Output", socket_type=bpy.types.NodeSocketColor))
                    case RenderPass(output=output) | NodeSource(output=output) as source:
                        found = option.of_optional(sockets.get(output)).to_result_with(partial(Fault.of, Reason.ABSENT, layer.node, member=output))
                        return combined(lambda found, sourced: sourced.at(found, bpy.types.NodeSocketColor), found, _sourced(layer_key, source, scene))
                    case Recombined() as source:

                        def inner(field: Key) -> Expr:
                            return group_input(item_key(layer_key, StackLayer.source, field))

                        filtered = self.filtering.map(lambda filtering: filtering.built(layer, source, luminance)).default_value(Ok(NOTHING))
                        return joined(lambda filtered, sourced: source.recombined(inner, sourced, scene, sockets, self.flags, lobe, filtered), filtered, _sourced(layer_key, source, scene))

            def grouped(prefix: Key, entry: Entry) -> Outcome[tuple[Key, CompositorEffect, NodeGroup]]:
                return self.rows.offering(type(entry.record)).bind(lambda row: row.grouped(self.identity, scene, entry, config).map(lambda group: (prefix, row, group)))

            def chained(source: Expr, entries: tuple[tuple[Key, CompositorEffect, NodeGroup], ...]) -> Outcome[Expr]:
                def step(done: Outcome[Expr], held: tuple[Key, CompositorEffect, NodeGroup]) -> Outcome[Expr]:
                    prefix, _, group = held

                    def placed(entering: Expr) -> Expr:
                        inputs = relayed(lambda key: entering if key == COLOR_INPUT.key else frame[key] if key in frame else group_input(item_key(prefix, key)), group.interface)
                        return switched(group_input(prefix), entering, functions.placed(group, inputs, COLOR_RESULT.key).keyed(prefix))

                    return done.map(placed)

                ordered = sorted(entries, key=lambda held: self.rows.rank(held[1]))
                return reduce(step, ordered, Ok(source)).map(lambda chain: switched(outer(EFFECTS), source, chain))

            def covered(original: Expr, content: Expr, panel: InterfacePanel) -> Outcome[_Unit]:
                keyed = coverage(layer.blend.masks, original, aspect, scale, lambda inner: outer(StackLayer.blend, Blend.masks, inner), config)
                matted = (
                    matte(luminance).map(
                        lambda group: Some(functions.placed(group, relayed(lambda inner: below if inner == COLOR_INPUT.key else outer(StackLayer.matte, inner), group.interface), KEY.key))
                    )
                    if layer.matte
                    else Ok(NOTHING)
                )

                def weighed(factors: tuple[Expr, ...]) -> Outcome[_Unit]:
                    mask = option.of_optional(reduce(lambda held, factor: held * factor, factors) if factors else None)
                    opacity = outer(StackLayer.blend, OPACITY.key)
                    weight = mask.map(lambda held: math("MULTIPLY", opacity, held)).default_value(opacity)
                    items = ((layer_key, content), *((layer.mask_part, held) for held in mask.to_list()))
                    mixing = mixed_back(layer_key, base, content, outer(StackLayer.blend, MODE.key), weight).map(Some) if layer_key in shown else Ok(NOTHING)
                    return mixing.map(lambda mixed: _Unit(content=with_alpha(content, weight, masked=True), composite=mixed, parts=items, panel=panel))

                return joined(lambda keyed, matted: weighed((*keyed.to_list(), *matted.to_list())), keyed, matted)

            def transformed(content: Expr) -> Expr:
                space = FrameSpace.of(content, aspect, scale)
                return space.placed(content, space.placement(*(outer(_AFFINE, socket.key) for socket in AFFINE.inputs)))

            def layer_panel(entries: tuple[tuple[Key, CompositorEffect, NodeGroup], ...]) -> InterfacePanel:
                def panel(part: Key, interface: Interface, toggle: Option[bool] = NOTHING) -> InterfacePanel:
                    return InterfacePanel.of(item_key(layer_key, part), interface, name=bpy.path.display_name(part), toggle=toggle)

                def entry_panel(prefix: Key, row: CompositorEffect, group: NodeGroup) -> InterfacePanel:
                    interface = Interface(inputs=tuple(socket for socket in group.interface.inputs if socket.key not in {COLOR_INPUT.key, *frame}), panels=group.interface.panels)
                    return InterfacePanel.of(prefix, interface, name=row.title, toggle=Some(True))

                sourcing = (panel(item_key(StackLayer.source), layer.source.interface),) if isinstance(layer.source, Recombined) else ()
                effects = msgspec.structs.replace(panel(item_key(EFFECTS), Interface(), Some(True)), panels=tuple(itertools.starmap(entry_panel, entries)))
                matting = (panel(item_key(StackLayer.matte), TRACK_MATTE),) if layer.matte else ()
                return InterfacePanel(key=layer_key, name=layer.name, panels=(*sourcing, effects, panel(_AFFINE, AFFINE), panel(item_key(StackLayer.blend), layer.blend.interface), *matting))

            def built(source: Expr, entries: tuple[tuple[Key, CompositorEffect, NodeGroup], ...]) -> Outcome[_Unit]:
                return chained(source, entries).map(transformed).bind(lambda content: covered(source, content, layer_panel(entries)))

            return joined(built, entering(), accumulated(map(grouped, layer.places, layer.effects)))

        def folded(luminance: NodeGroup, lobe: NodeGroup) -> Outcome[tuple[tuple[_Unit, ...], Expr]]:
            base = group_input(COLOR_INPUT.key, bpy.types.NodeSocketColor) if not record.layers or isinstance(record.layers[0].source, Adjustment) else canvas
            return reduce(
                lambda held, layer: held.bind(
                    lambda state: unit(layer, state[0][-1].content if state[0] else canvas, state[1], luminance, lobe).map(lambda made: ((*state[0], made), made.composite.default_value(state[1])))
                ),
                record.layers,
                Ok(((), base)),
            )

        def built(units: tuple[_Unit, ...], composite: Expr) -> Outcome[NodeGroup]:
            interface = Interface(inputs=(COLOR_INPUT, *FRAME), outputs=(COLOR_RESULT,), panels=tuple(held.panel for held in units))
            kept = tuple((held.content, *held.composite.to_list(), *(term for _, term in held.parts)) for held in units)
            rooted = tuple(root for held in kept for root in held)
            if not files:
                return functions.built(OWNERSHIP.key, interface, {COLOR_RESULT.key: composite.keeping(*rooted)}, bpy.types.CompositorNodeTree, name=Some(TITLE))
            return OutputFormat.exr(Output.DATA, layered=True).bind(lambda output: exported(units, composite, interface, kept, rooted, output))

        def exported(units: tuple[_Unit, ...], composite: Expr, interface: Interface, roots: tuple[tuple[Expr, ...], ...], rooted: tuple[Expr, ...], output: OutputFormat) -> Outcome[NodeGroup]:
            filed: tuple[tuple[str, Expr], ...] = (
                (COMPOSITE_PART, composite),
                *(item for held in units for item in held.parts),
                *((layer.composite_part, held.composite.default_value(composite)) for layer, held in zip(record.layers, units)),
            )
            members: Members = {Pathed.directory.path: bpy.app.tempdir, Pathed.file_name.path: stack_file(uid), **output.members(("format",))}
            files = Expr(
                kind=bpy.types.CompositorNodeOutputFile,
                inputs=tuple((str(index), term) for index, (_, term) in enumerate(filed)),
                members=members,
                content=Some(FileItems(items={str(index): FileItem(name=label, socket_type=DATA_TYPES[term.socket_type]) for index, (label, term) in enumerate(filed)})),
            )

            def enframed(group: NodeGroup, claimed: tuple[frozenset[Key], ...]) -> NodeGroup:
                owner = {node: index for index in reversed(range(len(claimed))) for node in claimed[index]}
                ordered = sorted(group.graph.nodes.items(), key=lambda row: owner.get(row[0], -1))
                partitions = {index: dict(nodes) for index, nodes in itertools.groupby(ordered, key=lambda row: owner.get(row[0], -1))}
                frames = {f"{layer.key}_frame": FrameNode(members={"label": layer.name}, nodes=partitions.get(index, {})) for index, layer in enumerate(record.layers)}
                return msgspec.structs.replace(group, graph=msgspec.structs.replace(group.graph, nodes={**partitions.get(-1, {}), **frames}))

            backdrop = lowered(bpy.types.CompositorNodeTree, canvas).map(lambda body: frozenset(body.nodes))
            claimed = backdrop.bind(lambda shared: accumulated(lowered(bpy.types.CompositorNodeTree, *held).map(lambda body: frozenset(body.nodes) - shared - {INPUTS}) for held in roots))
            return combined(enframed, functions.built(OWNERSHIP.key, interface, {COLOR_RESULT.key: composite.keeping(canvas, files, *rooted)}, bpy.types.CompositorNodeTree, name=Some(TITLE)), claimed)

        return joined(lambda luminance, lobe: folded(luminance, lobe).bind(lambda parts: built(*parts)), luminance_group(config), lobe_group())

    def refreshed(self) -> Outcome[Option[str]]:
        """Reconciles each scene stack, naming the undo step when any changed."""
        return accumulated(
            self.reconciled(scene, tree, bpy.context)
            for scene in bpy.data.scenes
            for tree in dict.fromkeys(tree for entry in scene.compositor_effects for tree in stacked_by(self.identity, entry.node_group).to_list())
        ).map(lambda changed: Some(f"Refresh {TITLE}s") if any(changed) else NOTHING)

    # --- [STACKS]

    def switched(self, scene: bpy.types.Scene, tree: bpy.types.NodeTree, context: bpy.types.Context) -> Outcome[None]:
        """Places a scene-owned stack in the head entry and keeps the screen's selection within its layers."""
        with ExitStack() as rollback:

            def copied() -> Outcome[bpy.types.CompositorNodeTree]:
                return typed(bpy.types.CompositorNodeTree, tree, tree.copy()).bind(lambda copy: OWNERSHIP.owned(self.identity, copy, of=Some(scene), scope=Some(rollback)))

            def placed(group: bpy.types.NodeTree) -> Outcome[None]:
                def replaced(held: tuple[bpy.types.SceneCompositorEffect, bpy.types.NodeTree]) -> Outcome[None]:
                    entry, prior = held
                    return written(entry, ("node_group",), group).map(lambda _: rollback.callback(setattr, entry, "node_group", prior)).bind(lambda _: relocated(scene, entry, 0)).map(lambda _: None)

                def selected(view: StackView) -> Outcome[None]:
                    last = max(0, len(self.layer_rows.struct(group).layers) - 1)
                    return written(view, ("active",), last).map(lambda _: None) if view.active > last else Ok(None)

                return (
                    self
                    .head(scene)
                    .to_option()
                    .map(replaced)
                    .default_with(lambda: added_entry(rollback, scene, group, name=Some(TITLE), at=Some(0)).map(lambda _: None))
                    .bind(lambda _: self.reconciled(scene, group, context))
                    .bind(lambda _: root_in(bpy.types.Screen, context).map(self.view.struct).map(selected).default_value(Ok(None)))
                )

            return retained((Ok(tree) if OWNERSHIP.marked(self.identity, tree).bind(lambda mark: mark.of) == Some(scene) else copied()).bind(placed), rollback)

    def made(self, scene: bpy.types.Scene, context: bpy.types.Context) -> Outcome[bpy.types.CompositorNodeTree]:
        """Creates an empty stack and places it in the head entry."""
        return OWNERSHIP.made(
            self.identity,
            partial(new_group, bpy.types.CompositorNodeTree, TITLE),
            filled=lambda group: self.store.write(group, {}).bind(lambda _: self.switched(scene, group, context)).map(lambda _: group),
            of=Some(scene),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _sourced(key: Key, source: RenderPass | NodeSource | Recombined, scene: bpy.types.Scene) -> Outcome[Expr]:
    """Builds the source node of the layer under `key` at default settings, keyed as the layer's source node."""
    node = item_key(key, StackLayer.source)
    match source:
        case RenderPass(layer=name) | Recombined(layer=name):
            return Ok(Expr(kind=bpy.types.CompositorNodeRLayers, members={"scene": IdName.of(scene), "layer": name}, key=Some(node)))
        case NodeSource(node=identifier):
            return subclass(bpy.types.Node, identifier).map(lambda kind: Expr(kind=kind, key=Some(node)))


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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LayerStackService", "Selection", "StageTarget", "nested_tree", "stacked_by"]
