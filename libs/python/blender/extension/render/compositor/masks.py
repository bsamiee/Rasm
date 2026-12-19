"""Compositor coverage, track mattes, and blend modes."""

from collections.abc import Callable, Mapping
from enum import Enum
import functools
from math import pi, radians, tau
from typing import Annotated, Final, TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec
import psdtags
import PyOpenColorIO

from rasm.records.faults import accumulated, Outcome

from ...data.lifecycle.identity import Key
from ...data.rna.descriptors import Descriptor
from ...nodes.groups import built, grouped, placed
from ...nodes.interface import DesiredItem, Interface, InterfacePanel, item_key, Socket
from ...nodes.items import MenuItem, MenuItems
from ...nodes.reconcile import NodeGroup
from ...nodes.terms import Expr, group_input, math, menu, mixed, Scalar, switched, Term, typed_mix, vector, xyz
from .color_ops import COLOR_INPUT, converted_color, hsy, logarithmic, straight, with_alpha
from .coordinates import dimensions, FrameSpace, shorter, uv_mapped
from .shapes import turned

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


# --- [ENUMS] ----------------------------------------------------------------------------


class MaskOperation(Enum):
    """Join of a key with the coverage of the masks before it, clamped to unit coverage."""

    _value_: "rna_enums.NodeMathItems"
    ADD = "MAXIMUM"
    SUBTRACT = "SUBTRACT"
    MULTIPLY = "MULTIPLY"


# --- [CONSTANTS] ------------------------------------------------------------------------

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
BLEND: Final[Key] = "blend"
MASKS_KEY: Final[Key] = "masks"
FORMULAS: Final = Descriptor.of(bpy.types.ShaderNodeMix, ("blend_type",), bpy.types.EnumProperty).prop
MODE: Final = Socket(
    key="mode", name="Blend", kind=bpy.types.NodeSocketMenu, description="Mix node formula mixing result with base", default_value=FORMULAS.enum_items["MIX"].name, items=MenuItems.of(FORMULAS).items
)
OPACITY: Final = Socket(key="opacity", kind=bpy.types.NodeSocketFloatFactor, description="Share of result mixed over base", default_value=1.0)
MIX_BASE: Final = Socket(key="base", kind=bpy.types.NodeSocketColor)
MIX_RESULT: Final = Socket(key="result", kind=bpy.types.NodeSocketColor)
MIX_WEIGHT: Final = msgspec.structs.replace(OPACITY, key="weight")


# --- [MODELS] ---------------------------------------------------------------------------


class Blend(msgspec.Struct, frozen=True, kw_only=True):
    """Count of the masks limiting where a result mixes over its base, mode and opacity held by the blend sockets."""

    masks: Annotated[int, msgspec.Meta(ge=0)] = 0

    @property
    def interface(self) -> Interface:
        """Mode and opacity sockets, then one panel per mask under `masks`."""
        return Interface(inputs=(MODE, OPACITY), panels=(InterfacePanel.of(MASKS_KEY, Interface(panels=masked(self.masks))),) if self.masks else ())

    @property
    def panel(self) -> InterfacePanel:
        """Blend panel of an entry group, its items keyed under `BLEND`."""
        return InterfacePanel.of(BLEND, self.interface)


# --- [OPERATIONS] -----------------------------------------------------------------------


def input_socket(socket: Socket) -> Expr:
    """Group input expression for `socket` at its own key and refined type."""
    return group_input(socket.key, socket.refined)


def luminance(config: PyOpenColorIO.Config, image: Term) -> Outcome[Expr]:
    """Places the working-space Y of an image."""
    return luminance_group(config).map(lambda group: placed(group, {COLOR_INPUT.key: image}, LUMINANCE.key))


def luminance_group(config: PyOpenColorIO.Config) -> Outcome[NodeGroup]:
    """Returns the working-space Y group from scene-linear conversion."""
    return converted_color("xyz", config, PyOpenColorIO.ROLE_SCENE_LINEAR, PyOpenColorIO.ROLE_INTERCHANGE_DISPLAY, input_socket(COLOR_INPUT)).bind(
        lambda xyz_space: built("working_luminance", Interface(inputs=(COLOR_INPUT,), outputs=(LUMINANCE,)), {LUMINANCE.key: xyz_space["Green"]}, bpy.types.CompositorNodeTree)
    )


def stroke_field(core: Expr, width: Scalar, /) -> tuple[Expr, Expr]:
    """Returns a mask's signed pixel distance and stroke width sampled at the nearest feature pixel."""
    signed = Expr(kind=bpy.types.CompositorNodeMaskToSDF, inputs=(("Mask", core),), socket="SDF")
    seeded = core * width
    step = vector("DIVIDE", (1.0, 1.0, 0.0), dimensions(seeded))
    nearest = signed.at("Nearest Pixel", bpy.types.NodeSocketIntVector2D)
    uv = vector("MULTIPLY_ADD", nearest, step, vector("MULTIPLY_ADD", step, (0.5, 0.5, 0.0), (0.0, 0.0, 1.0)))
    return signed, uv_mapped(seeded, uv, interpolation="Nearest")["Red"]


def centered_stroke(core: Expr, width: Scalar, /) -> Expr:
    """Expands a contour to an antialiased stroke of the declared pixel width."""
    signed, sampled = stroke_field(core, width)
    return math("MULTIPLY_ADD", signed, -1.0, sampled * 0.5, clamp=True)


@grouped(kind=bpy.types.CompositorNodeTree, key=Some("masks_edge"))
def edge(distance: Expr, softness: Expr) -> Mapping[Key, Expr]:
    """Smoothstep edge over a signed distance, an inclusive step at zero softness."""
    soft = Expr(
        kind=bpy.types.ShaderNodeMapRange,
        inputs=(("Value", distance), ("From Min", -softness), ("From Max", 0.0), ("To Min", 0.0), ("To Max", 1.0)),
        members={"interpolation_type": "SMOOTHSTEP", "clamp": True},
        socket="Result",
    )
    return {KEY.key: switched(softness > 0.0, 1.0 - (distance < 0.0), soft)}


@grouped(kind=bpy.types.CompositorNodeTree, key=Some("masks_band"))
def band(value: Expr, low: Expr, high: Expr, softness: Expr) -> Mapping[Key, Expr]:
    """Feathered interval key, empty when high is below low."""
    return {KEY.key: edge(value - low, softness) * edge(high - value, softness) * (1.0 - (high < low))}


def framed_key_group(key: Key, interface: Interface, body: Callable[[FrameSpace], Expr]) -> Outcome[NodeGroup]:
    """Builds a key group over the displayed frame of its image, its inputs after the frame heads."""
    framed = msgspec.structs.replace(interface, inputs=(*FRAMED_SOCKETS, *interface.inputs), outputs=(KEY,))
    return built(key, framed, {KEY.key: body(FrameSpace.of(*(input_socket(socket) for socket in FRAMED_SOCKETS)))}, bpy.types.CompositorNodeTree)


@functools.cache
def shape() -> Outcome[NodeGroup]:
    """Returns the rotated box and ellipse key group over the displayed frame."""
    outline, position, extent, rotation, feather = map(input_socket, SHAPE.inputs)

    def shaped(space: FrameSpace) -> Expr:
        plane = turned(space, position, rotation) / extent
        folded_pt = abs(plane)
        inside = menu(outline, {BOX_ITEM: math("MAXIMUM", folded_pt["X"], folded_pt["Y"]) < 1.0, ELLIPSE_ITEM: vector("DOT_PRODUCT", plane, plane) < 1.0}) * (shorter(extent) > 0.0)
        return Expr(kind=bpy.types.CompositorNodeBlur, inputs=(("Image", inside), ("Size", space.pixel_size(feather))), socket="Image")

    return framed_key_group("shape", SHAPE, shaped)


def outlined(image: Term, aspect: Term, scale: Term, outer: Callable[[Socket], Term]) -> Outcome[Expr]:
    """Places the shape key group over the displayed frame of an image."""
    framed: dict[Key, Term] = {COLOR_INPUT.key: image, ASPECT_SOCKET.key: aspect, SCALE_SOCKET.key: scale}
    return shape().map(lambda group: placed(group, {**framed, **{socket.key: outer(socket) for socket in SHAPE.inputs}}, KEY.key))


@functools.cache
def wipe() -> Outcome[NodeGroup]:
    """Returns the corner-normalized wipe group, exact at both ends."""
    completion, angle, softness = map(input_socket, TRANSITION.inputs)

    def traveled(space: FrameSpace) -> Expr:
        direction = xyz(math("COSINE", angle), math("SINE", angle))
        corner = space.extent * direction
        low, high = (math(operation, corner["X"], 0.0) + math(operation, corner["Y"], 0.0) for operation in ("MINIMUM", "MAXIMUM"))
        travel = (vector("DOT_PRODUCT", space.point, direction) - low) / (high - low)
        soft = Expr(
            kind=bpy.types.ShaderNodeMapRange,
            inputs=(("Value", completion * (softness + 1.0) - travel), ("From Min", 0.0), ("From Max", softness), ("To Min", 0.0), ("To Max", 1.0)),
            members={"interpolation_type": "LINEAR", "clamp": True},
            socket="Result",
        )
        revealed = switched(softness > 0.0, 1.0 - (travel > completion), soft)
        return switched(completion < 1.0, 1.0, switched(completion > 0.0, 0.0, revealed))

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
        hue_gate, saturation_gate, luminance_gate = (switched(group_input(panel.key), 1.0, key) for panel, key in keys)
        return hue_gate * saturation_gate * luminance_gate

    return (
        hsy(config, forward, straight(input_socket(COLOR_INPUT)))
        .bind(lambda color: logarithmic(forward, color).map(lambda logged: qualified(color, logged)))
        .bind(lambda key: built("qualifier", msgspec.structs.replace(QUALIFIER, inputs=(COLOR_INPUT,), outputs=(KEY,)), {KEY.key: key}, bpy.types.CompositorNodeTree))
    )


def matte(luminance_node_group: NodeGroup) -> Outcome[NodeGroup]:
    """Returns the track matte group keying clamped alpha or associated working-space Y."""
    image = input_socket(COLOR_INPUT)
    channel, complement = map(input_socket, TRACK_MATTE.inputs)
    selected = menu(channel, {ALPHA_ITEM: image["Alpha"], LUMINOUS_ITEM: placed(luminance_node_group, {COLOR_INPUT.key: image}, LUMINANCE.key)})
    clamped = Expr(kind=bpy.types.ShaderNodeClamp, inputs=(("Value", selected), ("Min", 0.0), ("Max", 1.0)), socket="Result")
    interface = msgspec.structs.replace(TRACK_MATTE, inputs=(COLOR_INPUT, *TRACK_MATTE.inputs), outputs=(KEY,))
    return built("track_matte", interface, {KEY.key: abs(complement - clamped)}, bpy.types.CompositorNodeTree)


def mask(config: PyOpenColorIO.Config) -> Outcome[NodeGroup]:
    """Returns the group joining one mask's key onto the running coverage of the masks before it."""
    heads = (*FRAMED_SOCKETS, RUNNING_SOCKET)
    shared = frozenset(socket.key for socket in heads)

    def placed_mask(item: MenuItem, group: NodeGroup) -> Expr:
        return placed(group, relayed(lambda key: group_input(key if key in shared else item_key(CHOICE_SOCKET.key, item.name.lower(), key)), group.interface), KEY.key)

    def keyed(groups: tuple[NodeGroup, ...]) -> Expr:
        key = abs(input_socket(INVERT_SOCKET) - menu(input_socket(CHOICE_SOCKET), {item: placed_mask(item, group) for item, group in zip(CHOICE_SOCKET.items, groups, strict=True)}))
        joins = {MenuItem.of(operation): math(operation.value, input_socket(RUNNING_SOCKET), key, clamp=True) for operation in MaskOperation}
        return menu(input_socket(OPERATION_SOCKET), joins)

    interface = msgspec.structs.replace(MASK, inputs=(*heads, *MASK.inputs), outputs=(COVERAGE_SOCKET,))
    return accumulated(build(config) for _, _, build in KEYING).map(keyed).bind(lambda key: built("mask", interface, {COVERAGE_SOCKET.key: key}, bpy.types.CompositorNodeTree))


def relayed(outer: Callable[[Key], Term], interface: Interface) -> dict[Key, Term]:
    """Returns operands for a group's input sockets and panel toggles."""

    def entering(item: DesiredItem) -> bool:
        match item:
            case InterfacePanel(toggle=toggle):
                return toggle.is_some()
            case (_, side):
                return side == "INPUT"

    return {key: outer(key) for key, item, _, _ in interface.walked() if entering(item)}


def masked(count: int) -> tuple[InterfacePanel, ...]:
    """Mask panels of a blend over `count` masks, each mask's items under `<index>`."""
    return tuple(InterfacePanel.of(str(index), MASK, name=f"Mask {index}") for index in range(1, count + 1))


def mask_coverage(count: int, image: Term, aspect: Term, scale: Term, outer: Callable[[Key], Expr], config: PyOpenColorIO.Config) -> Outcome[Option[Expr]]:
    """Returns chained coverage of `count` masks over the displayed frame, Nothing at zero count."""

    def chained(group: NodeGroup) -> Expr:
        frame = {COLOR_INPUT.key: image, ASPECT_SOCKET.key: aspect, SCALE_SOCKET.key: scale}
        first = menu(outer(item_key(1, OPERATION_SOCKET.key)), {MenuItem.of(operation): 0.0 if operation is MaskOperation.ADD else 1.0 for operation in MaskOperation})

        def step(running: Expr, index: int) -> Expr:
            operands = frame | {RUNNING_SOCKET.key: running}
            return placed(group, relayed(lambda key: operands[key] if key in operands else outer(item_key(index, key)), group.interface), COVERAGE_SOCKET.key)

        return functools.reduce(step, range(1, count + 1), first)

    return mask(config).map(lambda group: Some(chained(group))) if count else Ok(NOTHING)


def photoshop(name: str) -> psdtags.PsdBlendMode:
    """Photoshop mode of a Mix formula's menu item."""
    match next(item.identifier for item in FORMULAS.enum_items if item.name == name):
        case "MIX":
            return psdtags.PsdBlendMode.NORMAL
        case "ADD":
            return psdtags.PsdBlendMode.LINEAR_DODGE
        case "BURN":
            return psdtags.PsdBlendMode.COLOR_BURN
        case "DODGE":
            return psdtags.PsdBlendMode.COLOR_DODGE
        case "VALUE":
            return psdtags.PsdBlendMode.LUMINOSITY
        case identifier:
            return psdtags.PsdBlendMode[identifier]


@functools.cache
def mixback() -> Outcome[NodeGroup]:
    """Returns the shared HDR blend group mixing straight colors per formula over base by coverage."""
    base, result = input_socket(MIX_BASE), input_socket(MIX_RESULT)
    background, foreground = straight(base), straight(result)
    pure = menu(
        input_socket(MODE), {item: typed_mix(bpy.types.NodeSocketColor, 1.0, background, foreground, blend=formula.identifier) for formula, item in zip(FORMULAS.enum_items, MODE.items, strict=True)}
    )
    covered = with_alpha(with_alpha(mixed(base["Alpha"], foreground, pure), 1.0), result["Alpha"], masked=True)
    mixed_result = switched(pure.at(FORMULAS.enum_items["MIX"].name), covered, result)
    interface = Interface(inputs=(MIX_BASE, MIX_RESULT, MODE, MIX_WEIGHT), outputs=(COLOR_INPUT,))
    return built("mixback", interface, {COLOR_INPUT.key: mixed(input_socket(MIX_WEIGHT), base, mixed_result)}, bpy.types.CompositorNodeTree, name=Some("Mix Back"))


def mixed_back(key: Key, base: Term, result: Term, mode: Term, mask_weight: Term) -> Outcome[Expr]:
    """Places the shared mix-back group under the stored key `<key>_mixback`."""
    return mixback().map(lambda group: placed(group, {MIX_BASE.key: base, MIX_RESULT.key: result, MODE.key: mode, MIX_WEIGHT.key: mask_weight}, COLOR_INPUT.key).keyed(f"{key}_mixback"))


def blended(blend: Blend, base: Term, result: Expr, frame: tuple[Expr, Term, Term], config: PyOpenColorIO.Config) -> Outcome[Expr]:
    """Mixes a result back over its base through the blend panel's mode and opacity, weighted by its masks."""
    weight = group_input(item_key(BLEND, OPACITY.key))
    return (
        mask_coverage(blend.masks, *frame, lambda key: group_input(item_key(BLEND, MASKS_KEY, key)), config)
        .map(lambda held_mask: held_mask.map(lambda held: weight * held).default_value(weight))
        .bind(lambda weighted: mixed_back(BLEND, base, result, group_input(item_key(BLEND, MODE.key)), weighted))
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

KEYING: Final[tuple[tuple[MenuItem, Interface, Callable[[PyOpenColorIO.Config], Outcome[NodeGroup]]], ...]] = (
    (SHAPED_ITEM, SHAPE, lambda _: shape()),
    (QUALIFIED_ITEM, QUALIFIER, qualifier),
    (TRANSITIONED_ITEM, TRANSITION, lambda _: wipe()),
)
CHOICE_SOCKET: Final = Socket(key="key", kind=bpy.types.NodeSocketMenu, description="Shape, qualifier, or transition", default_value=SHAPED_ITEM.name, items=tuple(item for item, _, _ in KEYING))
OPERATION_SOCKET: Final = Socket(
    key="operation", kind=bpy.types.NodeSocketMenu, description="Join with the masks before it", default_value=MenuItem.of(MaskOperation.ADD).name, items=MenuItems.of(MaskOperation).items
)
INVERT_SOCKET: Final = Socket(key="invert", kind=bpy.types.NodeSocketBool, description="Select key complement")
MASK: Final = Interface(
    inputs=(CHOICE_SOCKET, OPERATION_SOCKET, INVERT_SOCKET),
    panels=tuple(InterfacePanel.of(item_key(CHOICE_SOCKET.key, item.name.lower()), interface, name=item.name, description=item.description) for item, interface, _ in KEYING),
)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "BLEND",
    "BOX_ITEM",
    "ELLIPSE_ITEM",
    "KEY",
    "LUMINANCE",
    "MODE",
    "OPACITY",
    "QUALIFIED_ITEM",
    "QUALIFIER",
    "SHAPE",
    "SHAPED_ITEM",
    "TRACK_MATTE",
    "TRANSITION",
    "TRANSITIONED_ITEM",
    "Blend",
    "blended",
    "centered_stroke",
    "edge",
    "luminance",
    "luminance_group",
    "mask_coverage",
    "matte",
    "mixed_back",
    "outlined",
    "photoshop",
    "qualifier",
    "relayed",
    "stroke_field",
    "wipe",
]
