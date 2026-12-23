"""Compositor effect evaluation graphs."""

from contextlib import nullcontext
from functools import partial
from typing import Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec
import PyOpenColorIO

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.resources import Resource
from rasm.compositing.color import transforms
from rasm.compositing.color.transforms import associated_color, COLOR_INPUT, COLOR_RESULT, converted_color, pointwise_color, with_alpha
from rasm.compositing.effects.camera_inputs import FRAME_ASPECT, FRAME_SCALE
from rasm.compositing.effects.graph_inputs import declared_inputs, GraphInputs, PreviewFrame
from rasm.compositing.effects.inputs import DerivedInputs
from rasm.compositing.effects.records import CompositorRecord, Entry, Mix, ResultOverBase
from rasm.compositing.operations.blending import blended
from rasm.compositing.operations.coordinates import PixelGrid, uv_mapped
from rasm.compositing.render_layers.nodes import output_ports, render_layer, render_layers
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.ids.ownership import Ownership
from rasm.datablocks.ids.references import IdName
from rasm.nodes.expressions.placement import group_input
from rasm.nodes.expressions.terms import Expr
from rasm.nodes.graphs.groups import build_group
from rasm.nodes.graphs.topology import NodeGroup
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.records import item_key
from rasm.nodes.interfaces.stock import StockInput, StockSpec
from rasm.nodes.trees.traversal import nested
from rasm.rasters.geometry.frames import Raster
from rasm.records.faults import joined, Outcome
from rasm.render_outputs.framing.overscan import FrameSize
from rasm.render_outputs.view_layers.passes import PassRequest

# --- [OPERATIONS] -----------------------------------------------------------------------


def effect_graph(
    identity: Identity,
    scene: bpy.types.Scene,
    record: Entry[CompositorRecord],
    config: PyOpenColorIO.Config,
    preview: Option[PreviewFrame],
    layer: str,
    request: Option[PassRequest],
    staged: Option[IdName] = NOTHING,
    *,
    inputs: Interface,
    framing: tuple[DerivedInputs, ...],
    mix: Mix,
    title: str,
    description: str | None,
    ownership: Ownership[bpy.types.NodeTree],
    rasters: Option[tuple[Raster, Raster]] = NOTHING,
) -> Outcome[NodeGroup]:
    """Builds effect evaluation over the entering image and requested render passes."""
    original = group_input(COLOR_INPUT)
    entering = staged.map(
        lambda image: uv_mapped(
            Expr(kind=bpy.types.CompositorNodeImage, members={"image": image}, socket="Image", socket_type=bpy.types.NodeSocketColor), PixelGrid.of(original).base, interpolation="Nearest"
        )
    ).default_value(original)
    linear = PyOpenColorIO.ROLE_SCENE_LINEAR
    space = option.of_optional(record.record.operation_space).filter(lambda name: name != linear)
    straight = mix is Mix.STRAIGHT
    derived = tuple(msgspec.structs.replace(socket, hide_in_modifier=True) for part in framing for socket in part.sockets)
    interface = Interface(outputs=(COLOR_RESULT,), inputs=(COLOR_INPUT, *inputs.inputs, *derived), panels=(*inputs.panels, *((record.blend.panel,) if mix is not Mix.REPLACE else ())))
    stocks = STOCK_INPUTS.get(identity).default_value(None)
    layer = request.map(lambda held: held.layer).default_value(layer)
    render = render_layer(scene, layer).keyed("render")
    kept = (render,) if request.filter(lambda held: bool(held.for_engine(scene.render.engine))).is_some() else ()
    source = transforms.straight(entering) if straight else entering

    def matrix(key: Key, inbound: str, outbound: str, term: Expr) -> Outcome[Expr]:
        convert = partial(converted_color, key, config, inbound, outbound)
        return convert(term) if straight else pointwise_color(f"{key}_scope", term, convert)

    def camera_raster() -> Outcome[Raster]:
        return rasters.map(lambda frames: Ok(frames[1])).default_with(lambda: FrameSize().bound(identity).bind(lambda frame: frame.rasters(scene)).map(lambda frames: frames[1]))

    def graph(resolved: Interface) -> Outcome[Expr | ResultOverBase]:
        sockets = {item.key: Socket(key=item.key, kind=bpy.types.NodeSocketBool) if isinstance(item, InterfacePanel) else item for item in declared_inputs(resolved)}
        color = space.map(lambda name: matrix("space_in", linear, name, source)).default_value(Ok(source))
        passes = (
            render_layers(
                scene,
                (layer,),
                lambda _layer, node: Ok(output_ports(node)),
                (node for tree in nested(effect.node_group for effect in scene.compositor_effects if effect.node_group is not None) for node in tree.nodes),
            ).map(lambda found: found[layer])
            if request.is_some()
            else Ok({})
        )
        return joined(
            lambda entering, outputs: record.record.graph(
                GraphInputs(identity=identity, config=config, color=entering, render=render, sockets=sockets, camera=camera_raster, output_ports=outputs, rasters=rasters, preview=preview)
            ),
            color,
            passes,
        )

    def output(key: Key, expression: Expr, alpha: Expr, *, association: Key) -> Outcome[Expr]:
        converted = space.map(lambda name: matrix(key, name, linear, expression)).default_value(Ok(expression))
        return converted.map(lambda term: associated_color(association, term, alpha["Alpha"])) if straight else converted

    def mixed(graphed: Expr | ResultOverBase) -> Outcome[Expr]:
        match graphed:
            case ResultOverBase(result=effect, base=background):
                result, base = output("space_out", effect, entering, association="color"), output("space_base", background, original, association="color_base")
            case effect:
                result, base = output("space_out", effect, entering, association="color"), Ok(original)

        def finished(color: Expr, background: Expr) -> Outcome[Expr]:
            alpha = original["Alpha"].keyed(item_key(COLOR_RESULT.key, "alpha_split"))
            result = with_alpha(color, alpha).keyed(item_key(COLOR_RESULT.key, "alpha")) if mix is Mix.INPUT else color
            frame = (original, group_input(FRAME_ASPECT), group_input(FRAME_SCALE))
            return Ok(result) if mix is Mix.REPLACE else blended(record.blend, background, result, frame, config)

        return joined(finished, result, base)

    def assembled(result: Expr) -> Outcome[NodeGroup]:
        return build_group(ownership.key, interface, {COLOR_RESULT.key: result.keeping(*kept)}, bpy.types.CompositorNodeTree, name=Some(title), stocks=stocks).map(
            lambda group: msgspec.structs.replace(
                group, single=ownership.single, graph=msgspec.structs.replace(group.graph, members=option.of_optional(description).map(lambda text: {"description": text}).default_value({}))
            )
        )

    return interface.resolved(stocks=stocks).bind(graph).bind(mixed).bind(assembled)


# --- [COMPOSITION] ----------------------------------------------------------------------

STOCK_INPUTS: Final = Resource[dict[StockInput, StockSpec]](made=lambda _: nullcontext({}))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["STOCK_INPUTS", "effect_graph"]
