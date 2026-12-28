"""Compositor coverage, track mattes, and blend modes."""

from collections.abc import Callable, Mapping
from enum import auto, Enum
import functools
from math import pi, radians, tau
from typing import Annotated, Final, TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec
import PyOpenColorIO

from rasm.compositing.color.transforms import converted_color, hsy, logarithmic, straight
from rasm.compositing.effects.graph_inputs import declared_inputs
from rasm.compositing.operations.coordinates import dimensions, FrameSpace, shorter, uv_mapped
from rasm.compositing.operations.filters import blurred
from rasm.compositing.operations.shapes import turned
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.conditions import menu_switch, switch
from rasm.nodes.expressions.values import clamp, combine_xyz, Expr, Input, math, vector_math
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.groups.functions import node_group
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.panels import Interface, InterfacePanel
from rasm.nodes.interfaces.sockets import PanelToggle, Socket
from rasm.records.faults import accumulated, Outcome
from rasm.records.fields import Identifier, NonNegative, Unit
from rasm.render.compositor_effects import COLOR_INPUT

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

KEY: Final = Socket(key="key", kind=bpy.types.NodeSocketFloat)
LUMINANCE: Final = Socket(key="luminance", kind=bpy.types.NodeSocketFloat)
BOX_ITEM: Final = MenuItem(name="Box")
ELLIPSE_ITEM: Final = MenuItem(name="Ellipse")
ALPHA_ITEM: Final = MenuItem(name="Alpha")
LUMINOUS_ITEM: Final = MenuItem(name="Luminance")
SHAPED_ITEM: Final = MenuItem(name="Shape", description="Box or ellipse with feathered edge")
QUALIFIED_ITEM: Final = MenuItem(name="Qualifier", description="Pixels selected by HSY hue, saturation, and luminance")
TRANSITIONED_ITEM: Final = MenuItem(name="Transition", description="Spatial wipe revealing a layer as completion rises")
SHAPE: Final = Interface(
    inputs=(
        Socket(key="outline", kind=bpy.types.NodeSocketMenu, description="Box or ellipse", default_value=ELLIPSE_ITEM.name, items=(BOX_ITEM, ELLIPSE_ITEM)),
        Socket(key="position", kind=bpy.types.NodeSocketVector2D, description="Center in frame fractions", default_value=(0.5, 0.5)),
        Socket(key="size", kind=bpy.types.NodeSocketVectorXYZ2D, description="Half extents over greater frame side", default_value=(0.1, 0.05)),
        Socket(key="rotation", kind=bpy.types.NodeSocketFloatAngle, description="Turn about center"),
        Socket(key="feather", kind=bpy.types.NodeSocketFloat, description="Edge blur radius over greater frame side", min_value=0.0),
    )
)
QUALIFIER: Final = Interface(
    panels=(
        InterfacePanel.of(
            "hue",
            Interface(
                inputs=(
                    Socket(key="center", kind=bpy.types.NodeSocketFloatAngle, description="HSY hue, magenta at zero and red at one sixth turn", default_value=tau / 6.0),
                    Socket(key="width", kind=bpy.types.NodeSocketFloatAngle, description="Hue span of full selection", min_value=0.0, max_value=tau, default_value=radians(30.0)),
                    Socket(key="softness", kind=bpy.types.NodeSocketFloatAngle, description="Ramp width beyond each edge", min_value=0.0, max_value=pi, default_value=radians(10.0)),
                )
            ),
            description="HSY hue range",
            toggle=Some(True),
        ),
        *(
            InterfacePanel.of(
                key,
                Interface(
                    inputs=(
                        Socket(key="low", kind=bpy.types.NodeSocketFloat, description="Lower bound of full selection", default_value=low),
                        Socket(key="high", kind=bpy.types.NodeSocketFloat, description="Upper bound of full selection", default_value=high),
                        Socket(key="softness", kind=bpy.types.NodeSocketFloat, description="Ramp width beyond each bound", min_value=0.0, default_value=softness),
                    )
                ),
                description=description,
                toggle=Some(False),
            )
            for key, description, low, high, softness in (("saturation", "HSY saturation range", 0.2, 1.0, 0.1), ("luminance", "HSY luminance in LIN-wrapped stops from gray", -2.0, 2.0, 1.0))
        ),
    )
)
TRANSITION: Final = Interface(
    inputs=(
        Socket(key="completion", kind=bpy.types.NodeSocketFloatFactor, description="Travel share, 0 hidden and 1 shown", default_value=0.5),
        Socket(key="angle", kind=bpy.types.NodeSocketFloatAngle, description="Travel direction, 0 running left to right"),
        Socket(key="softness", kind=bpy.types.NodeSocketFloatFactor, description="Edge ramp width over travel", default_value=0.1),
    )
)
TRACK_MATTE: Final = Interface(
    inputs=(
        Socket(key="channel", kind=bpy.types.NodeSocketMenu, description="Coverage channel of the layer beneath", default_value=ALPHA_ITEM.name, items=(ALPHA_ITEM, LUMINOUS_ITEM)),
        Socket(key="invert", kind=bpy.types.NodeSocketBool, description="Read channel complement"),
    )
)
COVERAGE_SOCKET: Final = Socket(key="coverage", kind=bpy.types.NodeSocketFloat)
ASPECT_SOCKET: Final = Socket(key="aspect", kind=bpy.types.NodeSocketFloat)
SCALE_SOCKET: Final = Socket(key="scale", kind=bpy.types.NodeSocketFloat)
FRAMED_SOCKETS: Final = (COLOR_INPUT, ASPECT_SOCKET, SCALE_SOCKET)
RUNNING_SOCKET: Final = Socket(key="running", kind=bpy.types.NodeSocketFloat)
FIRST_SOCKET: Final = Socket(key="first_mask", kind=bpy.types.NodeSocketBool, description="Starts a new coverage chain")
INVERT_SOCKET: Final = Socket(key="invert", kind=bpy.types.NodeSocketBool, description="Select key complement")

# --- [TYPES] ----------------------------------------------------------------------------


class MaskOperation(Enum):
    """Join of a key with the coverage of the masks before it, clamped to unit coverage."""

    _value_: "rna_enums.NodeMathItems"
    ADD = "MAXIMUM"
    SUBTRACT = "SUBTRACT"
    MULTIPLY = "MULTIPLY"


class MaskSource(DescribedEnum):
    """Where a mask comes from."""

    ALPHA = auto(), "The picture's own alpha"
    SHAPE = auto(), "A box or an ellipse"
    QUALIFIER = auto(), "Pixels of a range of hue, saturation and luminance"
    TRANSITION = auto(), "A wipe across the frame"


class MaskOutline(DescribedEnum):
    """Outline of a drawn mask or vignette."""

    BOX = auto(), "Rectangle"
    ELLIPSE = auto(), "Ellipse within the width and height"


class MatteChannel(DescribedEnum):
    """What a track matte reads of the layer beneath."""

    ALPHA = auto(), "How much the layer beneath covers"
    LUMINANCE = auto(), "How bright the layer beneath is"


class MaskShape(msgspec.Struct, frozen=True, kw_only=True):
    """Box or ellipse with a soft edge."""

    outline: Annotated[Input[MaskOutline], msgspec.Meta(description="Box or ellipse")] = MaskOutline.ELLIPSE
    position: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Center in frame fractions")] = (0.5, 0.5)
    size: Annotated[Input[tuple[NonNegative, NonNegative]], msgspec.Meta(description="Half width and half height over greater frame side")] = (0.1, 0.05)
    rotation: Annotated[Input[float], msgspec.Meta(description="Turn about the center", extra={"unit": "rad"})] = 0.0
    feather: Annotated[Input[NonNegative], msgspec.Meta(description="Blur radius of the edge over greater frame side")] = 0.0


class HueRange(msgspec.Struct, frozen=True, kw_only=True):
    """Hues that count as selected."""

    use: PanelToggle = True
    center: Annotated[Input[float], msgspec.Meta(description="Hue in the middle, magenta at zero and red at a sixth of a turn", extra={"unit": "rad"})] = tau / 6.0
    width: Annotated[Input[float], msgspec.Meta(ge=0.0, le=tau, description="Span of hues fully selected", extra={"unit": "rad"})] = radians(30.0)
    softness: Annotated[Input[float], msgspec.Meta(ge=0.0, le=pi, description="Width of the fade beyond each end", extra={"unit": "rad"})] = radians(10.0)


class Range(msgspec.Struct, frozen=True, kw_only=True):
    """Values that count as selected."""

    use: PanelToggle = False
    low: Annotated[Input[float], msgspec.Meta(description="Lowest value fully selected")] = 0.0
    high: Annotated[Input[float], msgspec.Meta(description="Highest value fully selected")] = 1.0
    softness: Annotated[Input[NonNegative], msgspec.Meta(description="Width of the fade beyond each end")] = 0.1


class Qualifier(msgspec.Struct, frozen=True, kw_only=True):
    """Pixels selected by their color, every range in use having to match."""

    hue: HueRange = HueRange()
    saturation: Annotated[Range, msgspec.Meta(description="Range of saturation")] = Range(low=0.2)
    luminance: Annotated[Range, msgspec.Meta(description="Range of luminance in stops from middle gray")] = Range(low=-2.0, high=2.0, softness=1.0)


class Transition(msgspec.Struct, frozen=True, kw_only=True):
    """Wipe that opens as it completes."""

    completion: Annotated[Input[Unit], msgspec.Meta(description="Share of the way across, hidden at 0 and shown at 1")] = 0.5
    angle: Annotated[Input[float], msgspec.Meta(description="Direction of travel, left to right at zero", extra={"unit": "rad"})] = 0.0
    softness: Annotated[Input[Unit], msgspec.Meta(description="Width of the edge over the way across")] = 0.1


class Mask(msgspec.Struct, frozen=True, kw_only=True):
    """Part of a picture that is worked on."""

    source: Annotated[Input[MaskSource], msgspec.Meta(description="Where the mask comes from")] = MaskSource.ALPHA
    invert: Annotated[Input[bool], msgspec.Meta(description="Select everything else")] = False
    shape: MaskShape = MaskShape()
    qualifier: Qualifier = Qualifier()
    transition: Transition = Transition()

    def coverage(self, image: Expr, aspect: Input[float], scale: Input[float], config: PyOpenColorIO.Config, /) -> Outcome[Expr]:
        """Coverage of the chosen source over the displayed frame of an image, inside a graph.

        Args:
            image: Picture the mask is taken from.
            aspect: Pixel aspect of the frame.
            scale: Share of the stored picture the frame covers.
            config: Color configuration a qualifier measures hue and luminance by.

        Returns:
            Coverage from 0 to 1, or the fault of a configuration that cannot measure luminance.
        """
        forward = PyOpenColorIO.TRANSFORM_DIR_FORWARD

        def chosen(color: Expr, logged: Expr) -> Expr:
            sources = {
                MaskSource.ALPHA: image["Alpha"],
                MaskSource.SHAPE: shape_mask(image, aspect, scale, self.shape),
                MaskSource.QUALIFIER: qualifier_mask(combine_xyz(color["Red"], color["Green"], logged["Blue"]), self.qualifier),
                MaskSource.TRANSITION: transition_mask(image, aspect, scale, self.transition),
            }
            return abs(self.invert - clamp(menu_switch(self.source, sources)))

        return hsy(config, forward, straight(image)).bind(lambda color: logarithmic(forward, color).map(functools.partial(chosen, color)))


class TrackMatte(msgspec.Struct, frozen=True, kw_only=True):
    """Shows a layer where the one beneath it covers or is bright."""

    channel: Annotated[Input[MatteChannel], msgspec.Meta(description="What of the layer beneath shows this one")] = MatteChannel.ALPHA
    invert: Annotated[Input[bool], msgspec.Meta(description="Show this layer everywhere else")] = False

    def coverage(self, below: Expr, config: PyOpenColorIO.Config, /) -> Outcome[Expr]:
        """Coverage read from the layer beneath, inside a graph.

        Returns:
            Coverage from 0 to 1, or the fault of a configuration that cannot measure luminance.
        """
        return luminance(config, below).map(lambda level: abs(self.invert - clamp(menu_switch(self.channel, {MatteChannel.ALPHA: below["Alpha"], MatteChannel.LUMINANCE: level}))))


OPERATION_SOCKET: Final = Socket(
    key="operation", kind=bpy.types.NodeSocketMenu, description="Join with the masks before it", default_value=MenuItem.of(MaskOperation.ADD).name, items=MenuItems.of(MaskOperation).items
)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [INPUTS]


def input_socket(socket: Socket) -> Expr:
    """Group input expression for `socket` at its own key and refined type."""
    return group_input(socket.key, socket.refined)


def relayed(outer: Callable[[Identifier], Input], interface: Interface) -> dict[Identifier, Input]:
    """Returns operands for a group's input sockets and panel toggles."""
    return {item.key: outer(item.key) for item in declared_inputs(interface)}


# --- [LUMINANCE]


def grayscale(image: Input, /) -> Expr:
    """Luminance of an image by the working space's own weights."""
    return Expr(kind=bpy.types.CompositorNodeRGBToBW, inputs=(("Image", image),), socket="Val")


def luminance(config: PyOpenColorIO.Config, image: Input) -> Outcome[Expr]:
    """Places the working-space Y of an image."""
    return luminance_group(config).map(lambda group: group.node({COLOR_INPUT.key: image}, LUMINANCE.key))


def luminance_group(config: PyOpenColorIO.Config) -> Outcome[NodeGroup]:
    """Returns the working-space Y group from scene-linear conversion."""
    return converted_color("xyz", config, PyOpenColorIO.ROLE_SCENE_LINEAR, PyOpenColorIO.ROLE_INTERCHANGE_DISPLAY, input_socket(COLOR_INPUT)).bind(
        lambda xyz_space: NodeGroup.of("working_luminance", Interface(inputs=(COLOR_INPUT,), outputs=(LUMINANCE,)), {LUMINANCE.key: xyz_space["Green"]}, bpy.types.CompositorNodeTree)
    )


# --- [EDGES]


def stroke_field(core: Expr, width: Input[float], /) -> tuple[Expr, Expr]:
    """Returns a mask's signed pixel distance and stroke width sampled at the nearest feature pixel."""
    signed = Expr(kind=bpy.types.CompositorNodeMaskToSDF, inputs=(("Mask", core),), socket="SDF")
    seeded = core * width
    step = vector_math("DIVIDE", (1.0, 1.0, 0.0), dimensions(seeded))
    nearest = signed.at("Nearest Pixel", bpy.types.NodeSocketIntVector2D)
    uv = vector_math("MULTIPLY_ADD", nearest, step, vector_math("MULTIPLY_ADD", step, (0.5, 0.5, 0.0), (0.0, 0.0, 1.0)))
    return signed, uv_mapped(seeded, uv, interpolation="Nearest")["Red"]


def centered_stroke(core: Expr, width: Input[float], /) -> Expr:
    """Expands a contour to an antialiased stroke of the declared pixel width."""
    signed, sampled = stroke_field(core, width)
    return math("MULTIPLY_ADD", signed, -1.0, sampled * 0.5, clamp=True)


@node_group(bpy.types.CompositorNodeTree, key="masks_edge")
def edge(distance: Expr, softness: Input[float]) -> Mapping[Identifier, Expr]:
    """Smoothstep edge over a signed distance, an inclusive step at zero softness."""
    soft = Expr(
        kind=bpy.types.ShaderNodeMapRange,
        inputs=(("Value", distance), ("From Min", math("MULTIPLY", softness, -1.0)), ("From Max", 0.0), ("To Min", 0.0), ("To Max", 1.0)),
        members={"interpolation_type": "SMOOTHSTEP", "clamp": True},
        socket="Result",
    )
    return {KEY.key: switch(math("GREATER_THAN", softness, 0.0), 1.0 - (distance < 0.0), soft)}


@node_group(bpy.types.CompositorNodeTree, key="masks_band")
def band(value: Expr, low: Input[float], high: Input[float], softness: Input[float]) -> Mapping[Identifier, Expr]:
    """Feathered interval key, empty when high is below low."""
    return {KEY.key: edge(value - low, softness) * edge(math("SUBTRACT", high, value), softness) * (1.0 - math("LESS_THAN", high, low))}


# --- [KEYS]


@node_group(bpy.types.CompositorNodeTree)
def shape_mask(image: Annotated[Expr, bpy.types.NodeSocketColor], aspect: Input[float], scale: Input[float], shape: MaskShape) -> Expr:
    """Coverage of a box or an ellipse over the displayed frame of an image."""
    frame, half = FrameSpace.of(image, aspect, scale), vector_math("MAXIMUM", shape.size, (0.0, 0.0, 0.0))
    plane = turned(frame, shape.position, shape.rotation) / half
    across = abs(plane)
    inside = menu_switch(shape.outline, {MaskOutline.BOX: math("MAXIMUM", across["X"], across["Y"]) < 1.0, MaskOutline.ELLIPSE: vector_math("DOT_PRODUCT", plane, plane) < 1.0})
    return blurred(inside * (shorter(half) > 0.0), frame.pixel_size(shape.feather), socket_type=bpy.types.NodeSocketFloat)


@node_group(bpy.types.CompositorNodeTree)
def transition_mask(image: Annotated[Expr, bpy.types.NodeSocketColor], aspect: Input[float], scale: Input[float], transition: Transition) -> Expr:
    """Coverage of a wipe over the displayed frame of an image, exactly empty at 0 and full at 1 whatever its angle."""
    frame, completion, softness = FrameSpace.of(image, aspect, scale), transition.completion, transition.softness
    direction = combine_xyz(math("COSINE", transition.angle), math("SINE", transition.angle))
    corner = frame.extent * direction
    low, high = (math(operation, corner["X"], 0.0) + math(operation, corner["Y"], 0.0) for operation in ("MINIMUM", "MAXIMUM"))
    travel = (vector_math("DOT_PRODUCT", frame.point, direction) - low) / (high - low)
    soft = math("DIVIDE", math("MULTIPLY", completion, math("ADD", softness, 1.0)) - travel, softness, clamp=True)
    revealed = switch(math("GREATER_THAN", softness, 0.0), 1.0 - (travel > completion), soft)
    return switch(math("LESS_THAN", completion, 1.0), 1.0, switch(math("GREATER_THAN", completion, 0.0), 0.0, revealed))


@node_group(bpy.types.CompositorNodeTree)
def qualifier_mask(measured: Annotated[Expr, bpy.types.NodeSocketVector], qualifier: Qualifier) -> Expr:
    """Coverage of the pixels whose hue, saturation and luminance lie in every range in use.

    Args:
        measured: Hue in turns, saturation, and luminance in stops from middle gray.
        qualifier: Ranges to select by.

    Returns:
        Coverage from 0 to 1, whole where no range is in use.
    """
    hue, saturation, level = qualifier.hue, qualifier.saturation, qualifier.luminance
    distance = pi - abs(abs(measured["X"] * tau - hue.center) % tau - pi)
    return (
        switch(hue.use, 1.0, edge(math("MULTIPLY", hue.width, 0.5) - distance, hue.softness))
        * switch(saturation.use, 1.0, band(measured["Y"], saturation.low, saturation.high, saturation.softness))
        * switch(level.use, 1.0, band(measured["Z"], level.low, level.high, level.softness))
    )


def framed_key_group(key: Identifier, interface: Interface, body: Callable[[FrameSpace], Expr]) -> Outcome[NodeGroup]:
    """Builds a key group over the displayed frame of its image, its inputs after the frame heads."""
    framed = msgspec.structs.replace(interface, inputs=(*FRAMED_SOCKETS, *interface.inputs), outputs=(KEY,))
    return NodeGroup.of(key, framed, {KEY.key: body(FrameSpace.of(*(input_socket(socket) for socket in FRAMED_SOCKETS)))}, bpy.types.CompositorNodeTree)


@functools.cache
def shape() -> Outcome[NodeGroup]:
    """Returns the rotated box and ellipse key group over the displayed frame."""
    outline, position, extent, rotation, feather = map(input_socket, SHAPE.inputs)

    def shaped(space: FrameSpace) -> Expr:
        plane = turned(space, position, rotation) / extent
        folded_pt = abs(plane)
        inside = menu_switch(outline, {BOX_ITEM: math("MAXIMUM", folded_pt["X"], folded_pt["Y"]) < 1.0, ELLIPSE_ITEM: vector_math("DOT_PRODUCT", plane, plane) < 1.0}) * (shorter(extent) > 0.0)
        return Expr(kind=bpy.types.CompositorNodeBlur, inputs=(("Image", inside), ("Size", space.pixel_size(feather))), socket="Image")

    return framed_key_group("shape", SHAPE, shaped)


def outlined(image: Input, aspect: Input, scale: Input, outer: Callable[[Socket], Input]) -> Outcome[Expr]:
    """Places the shape key group over the displayed frame of an image."""
    framed: dict[Identifier, Input] = {COLOR_INPUT.key: image, ASPECT_SOCKET.key: aspect, SCALE_SOCKET.key: scale}
    return shape().map(lambda group: group.node({**framed, **{socket.key: outer(socket) for socket in SHAPE.inputs}}, KEY.key))


@functools.cache
def wipe() -> Outcome[NodeGroup]:
    """Returns the corner-normalized wipe group, exact at both ends."""
    completion, angle, softness = map(input_socket, TRANSITION.inputs)

    def traveled(space: FrameSpace) -> Expr:
        direction = combine_xyz(math("COSINE", angle), math("SINE", angle))
        corner = space.extent * direction
        low, high = (math(operation, corner["X"], 0.0) + math(operation, corner["Y"], 0.0) for operation in ("MINIMUM", "MAXIMUM"))
        travel = (vector_math("DOT_PRODUCT", space.point, direction) - low) / (high - low)
        soft = Expr(
            kind=bpy.types.ShaderNodeMapRange,
            inputs=(("Value", completion * (softness + 1.0) - travel), ("From Min", 0.0), ("From Max", softness), ("To Min", 0.0), ("To Max", 1.0)),
            members={"interpolation_type": "LINEAR", "clamp": True},
            socket="Result",
        )
        revealed = switch(softness > 0.0, 1.0 - (travel > completion), soft)
        return switch(completion < 1.0, 1.0, switch(completion > 0.0, 0.0, revealed))

    return framed_key_group("wipe", TRANSITION, traveled)


def qualifier(config: PyOpenColorIO.Config) -> Outcome[NodeGroup]:
    """Returns the qualifier group over HSY hue and saturation under the config's luma weights, and log luminance."""
    forward = PyOpenColorIO.TRANSFORM_DIR_FORWARD

    def qualified(color: Expr, logged: Expr) -> Expr:
        hue, saturation, level = QUALIFIER.panels
        center, width, softness = map(input_socket, hue.inputs)
        distance = pi - abs(abs(color["Red"] * tau - center) % tau - pi)
        keys = (
            (hue, edge(width * 0.5 - distance, softness)),
            (saturation, band(color["Green"], *map(input_socket, saturation.inputs))),
            (level, band(logged["Blue"], *map(input_socket, level.inputs))),
        )
        hue_gate, saturation_gate, luminance_gate = (switch(group_input(panel.key), 1.0, key) for panel, key in keys)
        return hue_gate * saturation_gate * luminance_gate

    return (
        hsy(config, forward, straight(input_socket(COLOR_INPUT)))
        .bind(lambda color: logarithmic(forward, color).map(lambda logged: qualified(color, logged)))
        .bind(lambda key: NodeGroup.of("qualifier", msgspec.structs.replace(QUALIFIER, inputs=(COLOR_INPUT,), outputs=(KEY,)), {KEY.key: key}, bpy.types.CompositorNodeTree))
    )


def matte(luminance_node_group: NodeGroup) -> Outcome[NodeGroup]:
    """Returns the track matte group keying clamped alpha or associated working-space Y."""
    image = input_socket(COLOR_INPUT)
    channel, complement = map(input_socket, TRACK_MATTE.inputs)
    selected = menu_switch(channel, {ALPHA_ITEM: image["Alpha"], LUMINOUS_ITEM: luminance_node_group.node({COLOR_INPUT.key: image}, LUMINANCE.key)})
    clamped = Expr(kind=bpy.types.ShaderNodeClamp, inputs=(("Value", selected), ("Min", 0.0), ("Max", 1.0)), socket="Result")
    interface = msgspec.structs.replace(TRACK_MATTE, inputs=(COLOR_INPUT, *TRACK_MATTE.inputs), outputs=(KEY,))
    return NodeGroup.of("track_matte", interface, {KEY.key: abs(complement - clamped)}, bpy.types.CompositorNodeTree)


KEYING: Final[tuple[tuple[MenuItem, Interface, Callable[[PyOpenColorIO.Config], Outcome[NodeGroup]]], ...]] = (
    (SHAPED_ITEM, SHAPE, lambda _: shape()),
    (QUALIFIED_ITEM, QUALIFIER, qualifier),
    (TRANSITIONED_ITEM, TRANSITION, lambda _: wipe()),
)
CHOICE_SOCKET: Final = Socket(key="key", kind=bpy.types.NodeSocketMenu, description="Shape, qualifier, or transition", default_value=SHAPED_ITEM.name, items=tuple(item for item, _, _ in KEYING))

# --- [COVERAGE]


def masked(count: int) -> tuple[InterfacePanel, ...]:
    """Mask panels of a blend over `count` masks, each mask's items under `<index>`."""
    return tuple(InterfacePanel.of(str(index), MASK, name=f"Mask {index}") for index in range(1, count + 1))


def mask_coverage(count: int, image: Input, aspect: Input, scale: Input, outer: Callable[[Identifier], Expr], config: PyOpenColorIO.Config) -> Outcome[Option[Expr]]:
    """Returns chained coverage of `count` masks over the displayed frame, Nothing at zero count."""

    def chained(group: NodeGroup) -> Expr:
        frame = {COLOR_INPUT.key: image, ASPECT_SOCKET.key: aspect, SCALE_SOCKET.key: scale}

        def step(running: Input, index: int) -> Expr:
            operands = frame | {RUNNING_SOCKET.key: running, FIRST_SOCKET.key: index == 1}
            return group.node(relayed(lambda key: operands[key] if key in operands else outer(item_key(index, key)), group.interface), COVERAGE_SOCKET.key)

        return functools.reduce(step, range(2, count + 1), step(0.0, 1))

    return mask(config).map(lambda group: Some(chained(group))) if count else Ok(NOTHING)


def mask(config: PyOpenColorIO.Config) -> Outcome[NodeGroup]:
    """Returns the group joining one mask's key onto the running coverage of the masks before it."""
    heads = (*FRAMED_SOCKETS, RUNNING_SOCKET, FIRST_SOCKET)
    shared = frozenset(socket.key for socket in heads)

    def placed_mask(item: MenuItem, group: NodeGroup) -> Expr:
        return group.node(relayed(lambda key: group_input(key if key in shared else item_key(CHOICE_SOCKET.key, item.name.lower(), key)), group.interface), KEY.key)

    def keyed(groups: tuple[NodeGroup, ...]) -> Expr:
        key = abs(input_socket(INVERT_SOCKET) - menu_switch(input_socket(CHOICE_SOCKET), {item: placed_mask(item, group) for item, group in zip(CHOICE_SOCKET.items, groups, strict=True)}))
        running = input_socket(RUNNING_SOCKET)
        remaining = switch(input_socket(FIRST_SOCKET), running, 1.0)
        joins = {MenuItem.of(operation): math(operation.value, running if operation is MaskOperation.ADD else remaining, key, clamp=True) for operation in MaskOperation}
        return menu_switch(input_socket(OPERATION_SOCKET), joins)

    interface = msgspec.structs.replace(MASK, inputs=(*heads, *MASK.inputs), outputs=(COVERAGE_SOCKET,))
    return accumulated(build(config) for _, _, build in KEYING).map(keyed).bind(lambda key: NodeGroup.of("mask", interface, {COVERAGE_SOCKET.key: key}, bpy.types.CompositorNodeTree))


MASK: Final = Interface(
    inputs=(CHOICE_SOCKET, OPERATION_SOCKET, INVERT_SOCKET),
    panels=tuple(InterfacePanel.of(item_key(CHOICE_SOCKET.key, item.name.lower()), interface, name=item.name, description=item.description) for item, interface, _ in KEYING),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "ASPECT_SOCKET",
    "BOX_ITEM",
    "ELLIPSE_ITEM",
    "KEY",
    "KEYING",
    "LUMINANCE",
    "QUALIFIED_ITEM",
    "QUALIFIER",
    "SCALE_SOCKET",
    "SHAPE",
    "SHAPED_ITEM",
    "TRANSITION",
    "TRANSITIONED_ITEM",
    "Mask",
    "MaskOperation",
    "MaskOutline",
    "MaskSource",
    "MatteChannel",
    "TrackMatte",
    "centered_stroke",
    "edge",
    "grayscale",
    "luminance",
    "luminance_group",
    "mask_coverage",
    "masked",
    "matte",
    "outlined",
    "qualifier",
    "relayed",
    "stroke_field",
    "wipe",
]
