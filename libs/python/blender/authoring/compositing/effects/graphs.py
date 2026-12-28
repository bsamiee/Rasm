"""Node group of a compositor effect, and what its graph reads: the entering picture, the camera frame and the render passes."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import cached_property, partial
from types import MappingProxyType
from typing import Annotated, Final, Self

import bpy
from expression import Ok, option
import msgspec
import OpenImageIO
import PyOpenColorIO

from rasm.compositing.color import transforms
from rasm.compositing.color.transforms import associated_color, converted_color, pointwise_color
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Entry, Mix, ResultOverBase, stated
from rasm.compositing.operations.blending import mixed_back
from rasm.compositing.operations.coordinates import FrameSpace, PixelGrid, uv_mapped
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.values import length_scale, Value
from rasm.nodes.expressions.simplification import substituted
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, set_alpha, vector_math
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.interfaces.controls import controls, item_key, replace_controls
from rasm.nodes.interfaces.panels import Interface, InterfacePanel
from rasm.nodes.interfaces.sockets import Socket
from rasm.nodes.trees.traversal import nested
from rasm.rasters.frames import Raster, Rectangle
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.render.compositor_effects import COLOR_INPUT, COLOR_RESULT
from rasm.render.files.nodes import output_ports, OutputPorts, render_layer, render_layers
from rasm.render.resolution.overscan import base_framing, render_rasters, stated_rasters
from rasm.render.resolution.regions import Framing
from rasm.render.view_layers.passes import enable_passes, PassRequest
from rasm.render.view_layers.selection import rendered_layers

# --- [VALUES] ---------------------------------------------------------------------------

FRAME: Final[Identifier] = "frame"
FRAME_READS: Final[tuple[tuple[type[BpyStruct], bpy.types.Property], ...]] = (
    *((bpy.types.RenderSettings, bpy.types.RenderSettings.bl_rna.properties[name]) for name in ("pixel_aspect_x", "pixel_aspect_y", "resolution_x", "resolution_y", "resolution_percentage")),
    *((bpy.types.UnitSettings, bpy.types.UnitSettings.bl_rna.properties[name]) for name in ("system", "scale_length")),
)

# --- [TYPES] ----------------------------------------------------------------------------


class CameraFrame(msgspec.Struct, frozen=True, kw_only=True):
    """Frame a camera shows within the picture, held by hidden inputs of each effect.

    A graph reads the inputs, other code the numbers.
    """

    aspect: Annotated[Input[float], msgspec.Meta(description="Width of a pixel over its height")] = 1.0
    scale: Annotated[Input[float], msgspec.Meta(description="Share of the picture inside the camera, below 1 with overscan")] = 1.0
    meters: Annotated[Input[float], msgspec.Meta(description="Meters in a Blender unit")] = 1.0

    @property
    def values(self) -> dict[Identifier, Value]:
        """Values of the hidden inputs by key."""
        return {key: socket.default_value for key, part in controls(self, FRAME) for socket in (part.socket,) if socket is not None}

    @classmethod
    def of(cls, scene: bpy.types.Scene, namespace: str, /) -> Outcome[Self]:
        """Reads the pixel aspect, the share of the camera within the picture, and the unit scale of a scene, by the grids it states where it states any."""
        render, meters = scene.render, length_scale(scene.unit_settings)

        def framed(stated: tuple[Raster, Raster] | None, base: Framing | None) -> Self:
            if stated is None:
                return cls(aspect=render.pixel_aspect_x / render.pixel_aspect_y, scale=1.0 if base is None else base.size[0] / render.resolution_x, meters=meters)
            data, camera = stated
            across, up = map(float, data.step)
            return cls(aspect=across / up, scale=(camera.bounds.right - camera.bounds.left) / (data.bounds.right - data.bounds.left), meters=meters)

        return combined(stated_rasters(scene, namespace), base_framing(scene, namespace)).map(framed)

    def window(self, spec: OpenImageIO.ImageSpec, /) -> tuple[Rectangle, tuple[float, float]]:
        """Returns the rectangle a captured image covers in the camera frame, and the size of that frame, over its greater side."""
        aspect, scale = stated(self.aspect), stated(self.scale)
        greater = max(spec.full_width * aspect, spec.full_height) * scale
        margin = (1.0 - scale) / 2.0
        return (
            Rectangle(
                left=(spec.x - spec.full_x - margin * spec.full_width) * aspect / greater,
                bottom=(spec.full_y + spec.full_height - spec.y - spec.height - margin * spec.full_height) / greater,
                right=(spec.x + spec.width - spec.full_x - margin * spec.full_width) * aspect / greater,
                top=(spec.full_y + spec.full_height - spec.y - spec.full_height * margin) / greater,
            ),
            (spec.full_width * scale * aspect / greater, spec.full_height * scale / greater),
        )


FRAME_SOCKETS: Final = tuple(
    msgspec.structs.replace(socket, key=key, name=bpy.path.display_name(key), hide_in_modifier=True) for key, part in controls(CameraFrame(), FRAME) for socket in (part.socket,) if socket is not None
)
FRAME_INPUTS: Final = replace_controls(CameraFrame(), {socket.key: group_input(socket) for socket in FRAME_SOCKETS}, FRAME)


class GroupContext(msgspec.Struct, frozen=True, kw_only=True):
    """What a group is built for: the scene that runs it, and the namespace and color configuration it is built under.

    `view_layer` is the layer whose passes it reads, the first one that renders while `None`.
    `rasters` states the grids of its picture and `image` a prepared picture in place of the entering one, both for a single frame.
    """

    scene: bpy.types.Scene
    namespace: str
    config: PyOpenColorIO.Config
    view_layer: str | None = None
    rasters: tuple[Raster, Raster] | None = None
    image: IdName | None = None


class GraphInputs(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """What a graph reads besides its own controls."""

    context: GroupContext
    color: Expr
    render: Expr
    sockets: Mapping[Identifier, Socket]
    output_ports: OutputPorts = MappingProxyType({})

    @property
    def config(self) -> PyOpenColorIO.Config:
        """Color configuration the group is built under."""
        return self.context.config

    @property
    def namespace(self) -> str:
        """Name owned data-blocks are tagged under."""
        return self.context.namespace

    @property
    def rasters(self) -> tuple[Raster, Raster] | None:
        """Grids of the picture and its camera frame, `None` for a group that follows the render size."""
        return self.context.rasters

    @property
    def frame(self) -> CameraFrame:
        """Camera frame with each value reading its hidden input."""
        return FRAME_INPUTS

    def camera(self) -> Outcome[Raster]:
        """Reads the pixel grid of the camera frame at the size the scene renders now."""
        held = self.rasters
        return Ok(held[1]) if held is not None else render_rasters(self.context.scene, self.namespace).map(lambda found: found[1])

    def input(self, *path: object) -> Expr:
        """Reads an input by its key, for one an effect states apart from its record."""
        return group_input(self.sockets[item_key(*(part.key if isinstance(part, Socket | InterfacePanel) else part for part in path))])

    @cached_property
    def space(self) -> FrameSpace:
        """Positions within the camera frame of the entering picture."""

        def framed(data: Raster, camera: Raster) -> FrameSpace:
            width, height = data.bounds.right - data.bounds.left, data.bounds.top - data.bounds.bottom
            extent = combine_xyz(camera.bounds.right - camera.bounds.left, camera.bounds.top - camera.bounds.bottom)
            offset = (data.bounds.left - camera.bounds.left, data.bounds.bottom - camera.bounds.bottom)
            point = vector_math("MULTIPLY_ADD", PixelGrid.of(self.color).base, (width, height, 0.0), (*offset, 0.0))
            dx, dy = map(float, data.step)
            return FrameSpace(
                point=point,
                extent=extent,
                greater=math("DIVIDE", 1.0, dy),
                fraction=vector_math("DIVIDE", point, extent),
                scale=combine_xyz(1.0 / dx, 1.0 / dy),
                uv_scale=vector_math("DIVIDE", extent, (width, height, 1.0)),
                margin=combine_xyz((camera.bounds.left - data.bounds.left) / width, (camera.bounds.bottom - data.bounds.bottom) / height, 1.0),
            )

        return FrameSpace.of(self.color, self.frame.aspect, self.frame.scale) if self.rasters is None else framed(*self.rasters)

    @cached_property
    def passes(self) -> Mapping[str, str]:
        """Native pass identifiers by output name."""
        return MappingProxyType({name: identifier for name, (identifier, _) in self.output_ports.items()})

    def layer(self, socket: str, socket_type: type[bpy.types.NodeSocket] | None = None) -> Expr:
        """Reads a render pass by its name or identifier, in its own socket type unless one is given."""
        identifier, kind = self.output_ports.get(socket) or next((port for port in self.output_ports.values() if port[0] == socket), (socket, bpy.types.NodeSocketColor))
        return self.render.at(identifier, socket_type or kind)


# --- [OPERATIONS] -----------------------------------------------------------------------


def effect_group[R: CompositorRecord](effect: CompositorEffect[R], entry: Entry[R], context: GroupContext, /, *, scope: ExitStack | None = None) -> Outcome[NodeGroup]:
    """Builds the group an entry needs, after enabling the render passes it reads.

    Returns:
        The definition. Values of the entry stay out of it: every input defaults to what the effect's record declares, and the camera frame takes the last inputs.
    """
    scene, request = context.scene, entry.record.requested
    layers = (layer.name for layer in (*rendered_layers(scene), *(scene.view_layers if request is None else ())))
    layer = option.of_optional(context.view_layer or next(layers, None)).to_result_with(partial(Fault.of, Reason.ABSENT, scene, member="view layer"))

    def enabled(name: str) -> Outcome[tuple[str, PassRequest | None]]:
        if request is None:
            return Ok((name, None))
        asked = msgspec.structs.replace(request, layer=request.layer or name)
        return enable_passes(scene, (asked,), scope=scope).map(lambda _: (asked.layer or name, asked))

    return layer.bind(enabled).bind(lambda found: _built(effect, effect.structure(entry), context, *found))


def _built[R: CompositorRecord](effect: CompositorEffect[R], entry: Entry[R], context: GroupContext, layer: str, request: PassRequest | None, /) -> Outcome[NodeGroup]:
    scene, config, linear = context.scene, context.config, PyOpenColorIO.ROLE_SCENE_LINEAR
    original, straight = group_input(COLOR_INPUT), effect.mix is Mix.STRAIGHT
    prepared = Expr(kind=bpy.types.CompositorNodeImage, members={"image": context.image}, socket="Image", socket_type=bpy.types.NodeSocketColor)
    entering = original if context.image is None else uv_mapped(prepared, PixelGrid.of(original).base, interpolation="Nearest")
    source = transforms.straight(entering) if straight else entering
    space = None if entry.record.operation_space == linear else entry.record.operation_space
    render = render_layer(scene, layer).keyed("render")
    kept = (render,) if request is not None and request.written_by(scene.render.engine) else ()
    shown = effect.interface_of(entry)
    interface = msgspec.structs.replace(shown, outputs=(COLOR_RESULT,), inputs=(COLOR_INPUT, *shown.inputs, *FRAME_SOCKETS))

    def matrix(key: Identifier, inbound: str, outbound: str, term: Expr) -> Outcome[Expr]:
        convert = partial(converted_color, key, config, inbound, outbound)
        return convert(term) if straight else pointwise_color(f"{key}_scope", term, convert)

    def passes() -> Outcome[OutputPorts]:
        if request is None:
            return Ok({})
        live = (node for tree in nested(held.node_group for held in scene.compositor_effects if held.node_group is not None) for node in tree.nodes)
        return render_layers(scene, (layer,), lambda _layer, node: Ok(output_ports(node)), live).map(lambda found: found[layer])

    def read(resolved: Interface) -> tuple[Mapping[Identifier, Socket], Entry[R]]:
        sockets = {socket.key: socket for socket in resolved.input_sockets()}
        reads = {key: group_input(socket) for key, socket in sockets.items()}
        blend = None if entry.blend is None else replace_controls(entry.blend, reads, Entry.blend)
        return sockets, Entry(replace_controls(entry.record, reads), blend=blend)

    def output(key: Identifier, expression: Expr, alpha: Expr, *, association: Identifier) -> Outcome[Expr]:
        converted = Ok(expression) if space is None else matrix(key, space, linear, expression)
        return converted.map(lambda term: associated_color(association, term, alpha["Alpha"], black=substituted(term, source, (0.0, 0.0, 0.0, 0.0), "black"))) if straight else converted

    def mixing(held: Entry[R], graphed: Expr | ResultOverBase) -> Outcome[Expr]:
        match graphed:
            case ResultOverBase(result=result, base=background):
                sides = output("space_out", result, entering, association="color"), output("space_base", background, original, association="color_base")
            case result:
                sides = output("space_out", result, entering, association="color"), Ok(original)

        def finished(color: Expr, background: Expr) -> Outcome[Expr]:
            alpha = original["Alpha"].keyed(item_key(COLOR_RESULT.key, "alpha_split"))
            result = set_alpha(color, alpha).keyed(item_key(COLOR_RESULT.key, "alpha")) if effect.mix is Mix.INPUT else color
            if effect.mix is Mix.REPLACE or held.blend is None:
                return Ok(result)
            blend = held.blend
            return blend.coverage(original, FRAME_INPUTS.aspect, FRAME_INPUTS.scale, config).bind(
                lambda cover: mixed_back(item_key(Entry.blend), background, result, blend.mode, blend.opacity if cover is None else math("MULTIPLY", blend.opacity, cover))
            )

        return combined(*sides).bind(finished)

    def graphed(resolved: Interface) -> Outcome[Expr]:
        sockets, held = read(resolved)
        color = Ok(source) if space is None else matrix("space_in", linear, space, source)
        return combined(color, passes()).bind(
            lambda color, ports: held.record.graph(GraphInputs(context=context, color=color, render=render, sockets=sockets, output_ports=ports)).bind(partial(mixing, held))
        )

    def assembled(result: Expr) -> Outcome[NodeGroup]:
        members = {} if effect.description is None else {"description": effect.description}
        return NodeGroup.of(effect.kind, interface, {COLOR_RESULT.key: result.keeping(*kept)}, bpy.types.CompositorNodeTree, name=effect.title, members=members).map(
            lambda group: msgspec.structs.replace(group, single=False)
        )

    return interface.resolved().bind(graphed).bind(assembled)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["GraphInputs"]
