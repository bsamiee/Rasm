"""Node group of a layer stack: each layer through its effects and placement, mixed over the ones beneath and written to one layered file."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial, reduce
import itertools
from typing import Final

import bpy
from expression import Ok, option, Some
import msgspec

from rasm.compositing.effects.catalog import EffectCatalog
from rasm.compositing.effects.declaration import CompositorEffect, Entry
from rasm.compositing.effects.graphs import effect_group, FRAME_INPUTS, FRAME_SOCKETS, GroupContext
from rasm.compositing.operations.blending import mixed_back
from rasm.compositing.operations.coordinates import FrameSpace
from rasm.compositing.operations.masks import luminance_group
from rasm.compositing.stacks.layers import Adjustment, COMPOSITE_PART, LayerStack, NodeSource, OWNERSHIP, RenderPass, StackLayer, TITLE
from rasm.compositing.stacks.recombination import Recombined, TermFilter
from rasm.compositing.stacks.values import effects_key, settings
from rasm.datablocks.rna.structs import bpy_type
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.conditions import switch
from rasm.nodes.expressions.values import Expr, math, set_alpha
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.groups.graphs import Graph, INPUTS, Node
from rasm.nodes.interfaces.controls import item_key, replace_controls
from rasm.nodes.interfaces.panels import Interface, InterfacePanel
from rasm.nodes.interfaces.socket_types import DATA_TYPES
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.render.compositor_effects import COLOR_INPUT, COLOR_RESULT
from rasm.render.files.nodes import FileItem, FileItems, OutputPorts, render_layer
from rasm.render.formats import OutputFormat
from rasm.render.view_layers.passes import lobe_group, PassFlags
from rasm.render_jobs.outputs import Output

# --- [TYPES] ----------------------------------------------------------------------------

type Grouped = tuple[Entry, CompositorEffect, NodeGroup]


class LayerUnit(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One layer of a stack's graph: its picture weighted by its coverage, the composite through it where it takes part, and the parts a layered file gets."""

    content: Expr
    composite: Expr | None
    parts: tuple[tuple[str, Expr], ...]


# --- [VALUES] ---------------------------------------------------------------------------

SHARED: Final = frozenset((COLOR_INPUT.key, *(socket.key for socket in FRAME_SOCKETS)))

# --- [OPERATIONS] -----------------------------------------------------------------------


def stack_group(
    stack: LayerStack, catalog: EffectCatalog, context: GroupContext, offered: Mapping[Identifier, OutputPorts], uid: int, /, *, files: bool = True, scope: ExitStack | None = None
) -> Outcome[NodeGroup]:
    """Builds every layer and its matte, a hidden one included, and writes them to one layered file per frame.

    Args:
        stack: Layers as they are stored, every control at its default.
        catalog: Effects the layers use.
        context: Scene, namespace and color configuration the group is built for.
        offered: Outputs of each layer's source node.
        uid: Number in the name of the file.
        files: Whether the group writes its layers at all.
        scope: Undoes the render passes an effect turned on.

    Returns:
        The definition, or every fault of a source, an effect or a mask.
    """

    def grouped(layer: StackLayer, entry: Entry) -> Outcome[Grouped]:
        view_layer = layer.source.layer if isinstance(layer.source, RenderPass | Recombined) else None
        inside = msgspec.structs.replace(context, view_layer=view_layer)
        return catalog.find(type(entry.record)).bind(lambda effect: effect_group(effect, entry, inside, scope=scope).map(lambda group: (entry, effect, group)))

    def built(groups: tuple[tuple[Grouped, ...], ...], luminance: NodeGroup, lobe: NodeGroup) -> Outcome[NodeGroup]:
        interface = Interface(inputs=(COLOR_INPUT, *FRAME_SOCKETS), outputs=(COLOR_RESULT,), panels=tuple(map(layer_panel, stack.layers, groups)))
        return interface.resolved().bind(lambda resolved: _composed(stack, groups, context, offered, luminance, lobe, resolved, stack_file(uid) if files else None))

    return combined(accumulated(accumulated(grouped(layer, entry) for entry in layer.effects) for layer in stack.layers), luminance_group(context.config), lobe_group()).bind(built)


def layer_panel(layer: StackLayer, groups: tuple[Grouped, ...], /) -> InterfacePanel:
    """Returns the panel of a layer, its checkbox showing the layer, with a panel for its effects and each of its settings."""

    def effect_panel(entry: Entry, effect: CompositorEffect, group: NodeGroup) -> InterfacePanel:
        interface = Interface(inputs=tuple(socket for socket in group.interface.inputs if socket.key not in SHARED), panels=group.interface.panels)
        return InterfacePanel.of(entry.key, interface, name=effect.title, toggle=Some(True))

    effects = InterfacePanel(key=effects_key(layer), name="Effects", toggle=Some(True), panels=tuple(itertools.starmap(effect_panel, groups)))
    shown = (InterfacePanel.of(key, record, name=bpy.path.display_name(key.removeprefix(f"{layer.key}_"))) for key, record in settings(layer).items())
    return InterfacePanel(key=layer.key, name=layer.name, toggle=Some(True), panels=(*((effects,) if groups else ()), *shown))


def _composed(
    stack: LayerStack,
    groups: tuple[tuple[Grouped, ...], ...],
    context: GroupContext,
    offered: Mapping[Identifier, OutputPorts],
    luminance: NodeGroup,
    lobe: NodeGroup,
    interface: Interface,
    file: str | None,
    /,
) -> Outcome[NodeGroup]:
    scene, config, flags = context.scene, context.config, PassFlags.of()
    reads = {socket.key: group_input(socket) for socket in interface.input_sockets()}
    aspect, scale = FRAME_INPUTS.aspect, FRAME_INPUTS.scale
    taking_part = frozenset(layer.key for layer in stack.composited())
    ramp = Expr(kind=bpy.types.ShaderNodeTexGradient, members={"gradient_type": "LINEAR"}, socket="Color", socket_type=bpy.types.NodeSocketColor)
    canvas = set_alpha(ramp, 0.0, mask=True).keyed("canvas")

    def entering(layer: StackLayer, base: Expr, held: tuple[Grouped, ...]) -> Outcome[Expr]:
        ports = offered.get(layer.node, {})

        def filtered(source: Recombined) -> Outcome[TermFilter | None]:
            found = next(((entry, effect.terms) for entry, effect, _ in held if effect.terms is not None), None)
            if found is None:
                return Ok(None)
            entry, terms = found
            blend = None if entry.blend is None else replace_controls(entry.blend, reads, entry.key, Entry.blend)
            return terms(source, Entry(replace_controls(entry.record, reads, entry.key), blend=blend, key=entry.key), luminance)

        match layer.source:
            case Adjustment():
                return Ok(Expr(kind=bpy.types.NodeReroute, inputs=(("Input", base),), socket="Output", socket_type=bpy.types.NodeSocketColor))
            case RenderPass(output=output) | NodeSource(output=output) as source:
                port = option.of_optional(ports.get(output)).to_result_with(partial(Fault.of, Reason.ABSENT, layer.name, member=output))
                return combined(port, source_node(layer, scene)).map(lambda port, node: node.at(*port))
            case Recombined(recombination=recombination) as source:
                gained = msgspec.structs.replace(source, recombination=replace_controls(recombination, reads, layer.node))
                return combined(filtered(gained), source_node(layer, scene)).bind(lambda terms, node: gained.recombined(node, ports, flags, lobe, terms, transparent=scene.render.film_transparent))

    def through_effects(source: Expr, layer: StackLayer, held: tuple[Grouped, ...]) -> Expr:
        def step(color: Expr, row: Grouped) -> Expr:
            entry, _, group = row
            inputs = {
                socket.key: color if socket.key == COLOR_INPUT.key else reads[socket.key if socket.key in SHARED else item_key(entry.key, socket.key)] for socket in group.interface.input_sockets()
            }
            return switch(reads[entry.key], color, group.node(inputs, COLOR_RESULT.key).keyed(entry.key))

        return switch(reads[effects_key(layer)], source, reduce(step, held, source)) if held else source

    def unit(layer: StackLayer, held: tuple[Grouped, ...], below: Expr, base: Expr) -> Outcome[LayerUnit]:
        placement = replace_controls(layer.placement, reads, layer.key, StackLayer.placement)
        blend = replace_controls(layer.blend, reads, layer.key, StackLayer.blend)
        matte = None if layer.matte is None else replace_controls(layer.matte, reads, layer.key, StackLayer.matte)

        def weighed(source: Expr) -> Outcome[LayerUnit]:
            colored = through_effects(source, layer, held)
            content = placement.placed(colored, FrameSpace.of(colored, aspect, scale))
            masks = blend.coverage(source, aspect, scale, config)
            shown = Ok(None) if matte is None else matte.coverage(below, config)

            def finished(mask: Expr | None, track: Expr | None) -> Outcome[LayerUnit]:
                cover = mask if track is None else track if mask is None else mask * track
                weight = blend.opacity if cover is None else math("MULTIPLY", blend.opacity, cover)
                parts = ((layer.key, content), *(() if cover is None else ((layer.mask_part, cover),)))
                over = mixed_back(layer.key, base, content, blend.mode, weight).map(lambda mixed: switch(reads[layer.key], base, mixed)) if layer.key in taking_part else Ok(None)
                return over.map(lambda composite: LayerUnit(content=set_alpha(content, weight, mask=True), composite=composite, parts=parts))

            return combined(masks, shown).bind(finished)

        return entering(layer, base, held).bind(weighed)

    def stacked(done: tuple[tuple[LayerUnit, ...], Expr], row: tuple[StackLayer, tuple[Grouped, ...]]) -> Outcome[tuple[tuple[LayerUnit, ...], Expr]]:
        units, base = done
        layer, held = row
        return unit(layer, held, units[-1].content if units else canvas, base).map(lambda made: ((*units, made), base if made.composite is None else made.composite))

    def assembled(units: tuple[LayerUnit, ...], composite: Expr) -> Outcome[NodeGroup]:

        roots = tuple((held.content, *(() if held.composite is None else (held.composite,)), *(term for _, term in held.parts)) for held in units)

        def group(*extra: Expr) -> Outcome[NodeGroup]:
            result = composite.keeping(*extra, *itertools.chain.from_iterable(roots))
            return NodeGroup.of(OWNERSHIP.key, interface, {COLOR_RESULT.key: result}, bpy.types.CompositorNodeTree, name=TITLE)

        def framed(made: NodeGroup, claimed: tuple[frozenset[Identifier], ...]) -> NodeGroup:
            frames = {f"{layer.key}_frame": Node(kind=bpy.types.NodeFrame, members={"label": layer.name}) for layer in stack.layers}
            parents = {node: key for key, nodes in reversed(tuple(zip(frames, claimed, strict=True))) for node in nodes}
            nodes = {key: msgspec.structs.replace(node, parent=parents[key]) if key in parents else node for key, node in made.graph.nodes.items()}
            return msgspec.structs.replace(made, single=OWNERSHIP.single, saved=OWNERSHIP.persistence, graph=msgspec.structs.replace(made.graph, nodes={**frames, **nodes}))

        def filed(output: OutputFormat, name: str) -> Expr:

            parts = (
                (COMPOSITE_PART, composite),
                *(part for held in units for part in held.parts),
                *((layer.composite_part, composite if held.composite is None else held.composite) for layer, held in zip(stack.layers, units, strict=True)),
            )
            members: Mapping[str, Value] = {"directory": bpy.app.tempdir, "file_name": name, **output.members(("format",))}
            items = {str(index): part for index, part in enumerate(parts)}
            return Expr(
                kind=bpy.types.CompositorNodeOutputFile,
                inputs=tuple((key, term) for key, (_, term) in items.items()),
                members=members,
                content=Some(FileItems(items={key: FileItem(name=label, socket_type=DATA_TYPES[term.socket_type]) for key, (label, term) in items.items()})),
            )

        def claims(shared: Graph) -> Outcome[tuple[frozenset[Identifier], ...]]:
            common = frozenset(shared.nodes) | {INPUTS}
            return accumulated(Graph.of(bpy.types.CompositorNodeTree, *held).map(lambda body: frozenset(body.nodes) - common) for held in roots)

        claimed = Graph.of(bpy.types.CompositorNodeTree, canvas).bind(claims)
        made = group() if file is None else OutputFormat.exr(Output.DATA, layered=True).bind(lambda output: group(canvas, filed(output, file)))
        return combined(made, claimed).map(framed)

    first = group_input(COLOR_INPUT) if not stack.layers or isinstance(stack.layers[0].source, Adjustment) else canvas
    start: Outcome[tuple[tuple[LayerUnit, ...], Expr]] = Ok(((), first))
    return reduce(lambda done, row: done.bind(partial(stacked, row=row)), zip(stack.layers, groups, strict=True), start).bind(lambda found: assembled(*found))


def source_node(layer: StackLayer, scene: bpy.types.Scene, /) -> Outcome[Expr]:
    """Returns the source node of a layer at the settings it has in the tree."""
    match layer.source:
        case RenderPass(layer=name) | Recombined(layer=name):
            return Ok(render_layer(scene, name).keyed(layer.node))
        case NodeSource(node=identifier):
            return bpy_type(bpy.types.Node, identifier).map(lambda kind: Expr(kind=kind, key=Some(layer.node)))
        case Adjustment():
            return Ok(group_input(COLOR_INPUT))


def stack_file(uid: int, frame: int | None = None, /) -> str:
    """Returns the name of the layered file a stack writes, for one frame or for any."""
    return f"{OWNERSHIP.key}_{uid}_{'####' if frame is None else str(frame).zfill(4)}"


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
