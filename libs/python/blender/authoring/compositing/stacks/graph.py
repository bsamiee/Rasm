"""Compositor graph planning over ordered layers and effect groups."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import partial, reduce
import itertools
from operator import mul
from typing import Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import Seq
import msgspec
import PyOpenColorIO

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.color.transforms import with_alpha
from rasm.compositing.effects.camera_inputs import FRAME, FRAME_ASPECT, FRAME_SCALE
from rasm.compositing.effects.entries import COLOR_INPUT, COLOR_RESULT
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.records import CompositorRecord, Entry
from rasm.compositing.effects.registration import SceneEffects
from rasm.compositing.operations.blending import Blend, mixed_back, MODE, OPACITY
from rasm.compositing.operations.coordinates import FrameSpace
from rasm.compositing.operations.masks import KEY, luminance_group, mask_coverage, matte, relayed, TRACK_MATTE
from rasm.compositing.render_layers.nodes import OutputPorts, render_layer
from rasm.compositing.render_layers.recombination import Recombined, TermFilter
from rasm.compositing.stacks.layers import Adjustment, COMPOSITE_PART, EFFECTS, LayerStack, NodeSource, OWNERSHIP, RenderPass, StackLayer, TITLE
from rasm.datablocks.rna.structs import bpy_type
from rasm.nodes.expressions.choices import switched
from rasm.nodes.expressions.lowering import lower_expressions
from rasm.nodes.expressions.placement import group_input, place_group
from rasm.nodes.expressions.terms import Expr, math
from rasm.nodes.graphs.groups import build_group
from rasm.nodes.graphs.topology import INPUTS, Members, Node, NodeGroup
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.records import item_key
from rasm.nodes.interfaces.sockets import DATA_TYPES
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.render_jobs.outputs import Output
from rasm.render_outputs.files.nodes import FileItem, FileItems
from rasm.render_outputs.formats.images import OutputFormat
from rasm.render_outputs.paths.templates import Pathed
from rasm.render_outputs.view_layers.passes import lobe_group, PassFlags

# --- [VALUES] ---------------------------------------------------------------------------

AFFINE: Final = Interface(
    inputs=(
        Socket(key="position", kind=bpy.types.NodeSocketVector2D, description="Offset in frame fractions", default_value=(0.0, 0.0)),
        Socket(key="rotation", kind=bpy.types.NodeSocketFloatAngle, description="Turn about pivot"),
        Socket(key="scale", kind=bpy.types.NodeSocketVector2D, description="Signed factor per frame axis", default_value=(1.0, 1.0)),
        Socket(key="skew", kind=bpy.types.NodeSocketVector2D, description="Horizontal and vertical shear angles", default_value=(0.0, 0.0)),
        Socket(key="pivot", kind=bpy.types.NodeSocketVector2D, description="Fixed point of scale, shear, and rotation", default_value=(0.5, 0.5)),
    )
)

AFFINE_KEY: Final[Identifier] = "affine"

# --- [TYPES] ----------------------------------------------------------------------------


class TermFiltering(msgspec.Struct, frozen=True, kw_only=True):
    """Term filter a recombined layer builds from its first effect of `record`, reading that effect's inputs and requested passes."""

    record: type[CompositorRecord]
    filter: Callable[[Recombined, Callable[[Identifier], Expr], NodeGroup], Outcome[TermFilter]]

    def matched(self, layer: StackLayer) -> Option[int]:
        """One-based place of the first effect of the configured record type."""
        return Seq(enumerate(layer.effects, 1)).try_pick(lambda pair: Some(pair[0]) if isinstance(pair[1].record, self.record) else NOTHING)

    def built(self, layer: StackLayer, source: Recombined, luminance: NodeGroup) -> Outcome[Option[TermFilter]]:
        """Builds the filter over the layer's matched entry, reading its inputs under the entry's place."""
        return self.matched(layer).map(lambda index: self.filter(source, lambda key: group_input(item_key(layer.key, EFFECTS, index, key)), luminance).map(Some)).default_value(Ok(NOTHING))


class LayerUnit(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One layer of a planned group: weighted content, composite while shown, file parts, and interface panel."""

    content: Expr
    composite: Option[Expr]
    parts: tuple[tuple[str, Expr], ...]
    panel: InterfacePanel


# --- [OPERATIONS] -----------------------------------------------------------------------


def planned(
    identity: Identity,
    rows: SceneEffects,
    filtering: Option[TermFiltering],
    flags: PassFlags,
    config: PyOpenColorIO.Config,
    scene: bpy.types.Scene,
    record: LayerStack,
    offered: Mapping[Identifier, OutputPorts],
    uid: int,
    *,
    files: bool = True,
    scope: Option[ExitStack] = NOTHING,
) -> Outcome[NodeGroup]:
    """Builds every layer and its matte even when its composite is hidden, framed per layer and filed to one multilayer data frame."""
    shown = frozenset(layer.key for layer, _ in record.composited())
    frame = {socket.key: group_input(socket) for socket in FRAME}
    aspect, scale = frame[FRAME_ASPECT.key], frame[FRAME_SCALE.key]
    ramp = Expr(kind=bpy.types.ShaderNodeTexGradient, members={"gradient_type": "LINEAR"}, socket="Color", socket_type=bpy.types.NodeSocketColor)
    canvas = with_alpha(ramp, 0.0, masked=True).keyed("canvas")

    def unit(layer: StackLayer, below: Expr, base: Expr, luminance: NodeGroup, lobe: NodeGroup) -> Outcome[LayerUnit]:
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
                    return combined(found, source_node_expr(layer.node, source, scene)).map(lambda port, node: node.at(*port))
                case Recombined() as source:

                    def inner(field: Identifier) -> Expr:
                        return group_input(item_key(layer_key, StackLayer.source, field))

                    filtered = filtering.map(lambda filtering: filtering.built(layer, source, luminance)).default_value(Ok(NOTHING))
                    return combined(filtered, source_node_expr(layer.node, source, scene)).bind(
                        lambda filtered_term, sourced_expr: source.recombined(inner, sourced_expr, scene, sockets, flags, lobe, filtered_term)
                    )

        def grouped_entry(prefix: Identifier, entry: Entry) -> Outcome[tuple[Identifier, CompositorEffect, NodeGroup]]:
            view_layer = Some(layer.source.layer) if isinstance(layer.source, RenderPass | Recombined) else NOTHING
            return rows.offering(type(entry.record)).bind(lambda row: row.grouped(identity, scene, entry, config, view_layer=view_layer, scope=scope).map(lambda group: (prefix, row, group)))

        def chained(source: Expr, entries: tuple[tuple[Identifier, CompositorEffect, NodeGroup], ...]) -> Expr:
            def step(entering_color: Expr, held: tuple[Identifier, CompositorEffect, NodeGroup]) -> Expr:
                prefix, _, group = held
                inputs = relayed(lambda key: entering_color if key == COLOR_INPUT.key else frame[key] if key in frame else group_input(item_key(prefix, key)), group.interface)
                return switched(group_input(prefix), entering_color, place_group(group, inputs, COLOR_RESULT.key).keyed(prefix))

            ordered_entries = sorted(entries, key=lambda held: rows.rank(held[1]))
            return switched(outer(EFFECTS), source, reduce(step, ordered_entries, source))

        def covered(original: Expr, content: Expr, panel: InterfacePanel) -> Outcome[LayerUnit]:
            keyed_masks = mask_coverage(layer.blend.masks, original, aspect, scale, lambda inner: outer(StackLayer.blend, Blend.masks, inner), config)
            matted = (
                matte(luminance).map(lambda group: Some(place_group(group, relayed(lambda inner: below if inner == COLOR_INPUT.key else outer(StackLayer.matte, inner), group.interface), KEY.key)))
                if layer.matte
                else Ok(NOTHING)
            )

            def weighed(factors: tuple[Expr, ...]) -> Outcome[LayerUnit]:
                mask = Some(reduce(mul, factors)) if factors else NOTHING
                opacity = outer(StackLayer.blend, OPACITY.key)
                weight = mask.map(lambda held: math("MULTIPLY", opacity, held)).default_value(opacity)
                items = ((layer_key, content), *((layer.mask_part, held) for held in mask.to_list()))
                mixing = mixed_back(layer_key, base, content, outer(StackLayer.blend, MODE.key), weight).map(Some) if layer_key in shown else Ok(NOTHING)
                return mixing.map(lambda mixed: LayerUnit(content=with_alpha(content, weight, masked=True), composite=mixed, parts=items, panel=panel))

            return combined(keyed_masks, matted).bind(lambda keyed_m, matted_m: weighed((*keyed_m.to_list(), *matted_m.to_list())))

        def transformed(content: Expr) -> Expr:
            space = FrameSpace.of(content, aspect, scale)
            return space.placed(content, space.placement(*(outer(AFFINE_KEY, socket.key) for socket in AFFINE.inputs)))

        def layer_panel(entries: tuple[tuple[Identifier, CompositorEffect, NodeGroup], ...]) -> InterfacePanel:
            def panel(part: Identifier, interface: Interface, toggle: Option[bool] = NOTHING) -> InterfacePanel:
                return InterfacePanel.of(item_key(layer_key, part), interface, name=bpy.path.display_name(part), toggle=toggle)

            def entry_panel(prefix: Identifier, row: CompositorEffect, group: NodeGroup) -> InterfacePanel:
                interface = Interface(inputs=tuple(socket for socket in group.interface.inputs if socket.key not in {COLOR_INPUT.key, *frame}), panels=group.interface.panels)
                return InterfacePanel.of(prefix, interface, name=row.title, toggle=Some(True))

            sourcing = (panel(item_key(StackLayer.source), layer.source.interface),) if isinstance(layer.source, Recombined) else ()
            effects_panel = msgspec.structs.replace(panel(item_key(EFFECTS), Interface(), Some(True)), panels=tuple(itertools.starmap(entry_panel, entries)))
            matting = (panel(item_key(StackLayer.matte), TRACK_MATTE),) if layer.matte else ()
            return InterfacePanel(key=layer_key, name=layer.name, panels=(*sourcing, effects_panel, panel(AFFINE_KEY, AFFINE), panel(item_key(StackLayer.blend), layer.blend.interface), *matting))

        def built_unit(source: Expr, entries: tuple[tuple[Identifier, CompositorEffect, NodeGroup], ...]) -> Outcome[LayerUnit]:
            return covered(source, transformed(chained(source, entries)), layer_panel(entries))

        return combined(entering(), accumulated(map(grouped_entry, layer.places, layer.effects))).bind(built_unit)

    def folded(luminance: NodeGroup, lobe: NodeGroup) -> Outcome[tuple[tuple[LayerUnit, ...], Expr]]:
        base = group_input(COLOR_INPUT) if not record.layers or isinstance(record.layers[0].source, Adjustment) else canvas
        return reduce(
            lambda held, layer: held.bind(
                lambda state: unit(layer, state[0][-1].content if state[0] else canvas, state[1], luminance, lobe).map(lambda made: ((*state[0], made), made.composite.default_value(state[1])))
            ),
            record.layers,
            Ok(((), base)),
        )

    def built_stack(units: tuple[LayerUnit, ...], composite: Expr) -> Outcome[NodeGroup]:
        interface = Interface(inputs=(COLOR_INPUT, *FRAME), outputs=(COLOR_RESULT,), panels=tuple(held.panel for held in units))
        roots = tuple((held.content, *held.composite.to_list(), *(term for _, term in held.parts)) for held in units)
        rooted_terms = tuple(itertools.chain.from_iterable(roots))
        filed: tuple[tuple[str, Expr], ...] = (
            (COMPOSITE_PART, composite),
            *(item for held in units for item in held.parts),
            *((layer.composite_part, held.composite.default_value(composite)) for layer, held in zip(record.layers, units)),
        )

        def group(*extra: Expr) -> Outcome[NodeGroup]:
            return build_group(OWNERSHIP.key, interface, {COLOR_RESULT.key: composite.keeping(*extra, *rooted_terms)}, bpy.types.CompositorNodeTree, name=Some(TITLE))

        def enframed(built: NodeGroup, claimed: tuple[frozenset[Identifier], ...]) -> NodeGroup:
            frames = {f"{layer.key}_frame": Node(kind=bpy.types.NodeFrame, members={"label": layer.name}) for layer in record.layers}
            parents = {node: key for key, nodes in reversed(tuple(zip(frames, claimed, strict=True))) for node in nodes}
            nodes = {key: msgspec.structs.replace(node, parent=parents[key]) if key in parents else node for key, node in built.graph.nodes.items()}
            return msgspec.structs.replace(built, graph=msgspec.structs.replace(built.graph, nodes={**frames, **nodes}))

        def exported(output: OutputFormat) -> Outcome[NodeGroup]:
            members: Members = {Pathed.directory.path: bpy.app.tempdir, Pathed.file_name.path: stack_file(uid), **output.members(("format",))}
            parts = {str(index): part for index, part in enumerate(filed)}
            file_node = Expr(
                kind=bpy.types.CompositorNodeOutputFile,
                inputs=tuple((key, term) for key, (_, term) in parts.items()),
                members=members,
                content=Some(FileItems(items={key: FileItem(name=label, socket_type=DATA_TYPES[term.socket_type]) for key, (label, term) in parts.items()})),
            )
            backdrop = lower_expressions(bpy.types.CompositorNodeTree, canvas).map(lambda body: frozenset(body.nodes) | {INPUTS})
            claimed = backdrop.bind(lambda shared: accumulated(lower_expressions(bpy.types.CompositorNodeTree, *held).map(lambda body: frozenset(body.nodes) - shared) for held in roots))
            return combined(group(canvas, file_node), claimed).map(enframed)

        return OutputFormat.exr(Output.DATA, layered=True).bind(exported) if files else group()

    return combined(luminance_group(config), lobe_group()).bind(lambda luminance, lobe: folded(luminance, lobe).bind(lambda parts: built_stack(*parts)))


def source_node_expr(node: Identifier, source: RenderPass | NodeSource | Recombined, scene: bpy.types.Scene) -> Outcome[Expr]:
    """Builds the source node of the layer under `key` at default settings."""
    match source:
        case RenderPass(layer=name) | Recombined(layer=name):
            return Ok(render_layer(scene, name).keyed(node))
        case NodeSource(node=identifier):
            return bpy_type(bpy.types.Node, identifier).map(lambda kind: Expr(kind=kind, key=Some(node)))


def stack_file(uid: int, frame: Option[int] = NOTHING) -> str:
    """Returns the File Output name of a stack group's multilayer frame."""
    return f"{OWNERSHIP.key}_{uid}_{frame.map(lambda number: str(number).zfill(4)).default_value('####')}"


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AFFINE", "TermFiltering", "stack_file"]
