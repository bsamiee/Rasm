"""Compositor geometry: frame spaces, pixel grids, homographies, borders, SDF shapes, masks, blend modes, and procedural texture bases."""

from collections.abc import Callable, Mapping
from enum import Enum, IntEnum
import functools
from itertools import starmap
from math import pi, radians, tau
from types import MappingProxyType, MemberDescriptorType
from typing import Annotated, Final, get_args, Literal, Protocol, Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
import numpy
import OpenImageIO
import psdtags
import PyOpenColorIO

from rasm.imaging.geometry.arithmetic import periodic, WaveProfile
from rasm.imaging.geometry.frames import Homography
from rasm.records import accumulated, Case, Fault, joined, Outcome, Positive, Reason

from ...data.lifecycle.identity import Key
from ...data.rna.descriptors import Descriptor, Value
from ...nodes import textures
from ...nodes.expressions import built, EXPRESSIONS, grouped, placed
from ...nodes.graph import composed, End, equal, Expr, group_input, inverted, math, matrix, menu, menus, mixed, Scalar, switched, Term, transform, transformed, typed_mix, vector, where, xyz
from ...nodes.interface import decoded, DesiredItem, Interface, InterfacePanel, item_key, MenuItem, MenuItems, Socket, StockInput
from ...nodes.reconcile import NodeGroup
from .color_ops import AXES, COLOR_INPUT, converted_color, hsy, logarithmic, straight, with_alpha

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Basis = Perlin | Voronoi | Wave | Gabor | Magic | White
type PathStep = Key | Socket | InterfacePanel


class InputReader(Protocol):
    """Minimal graph input reader satisfied by `GraphInputs` without introducing a cyclic dependency on `effects`."""

    def input(self, *path: PathStep) -> Expr:
        """Reads an input expression by path."""
        ...


class Border(IntEnum):
    """Sampling past an image edge, valued by OpenImageIO's wrap mode."""

    BLACK = OpenImageIO.Wrap.Black.value
    CLAMP = OpenImageIO.Wrap.Clamp.value
    PERIODIC = OpenImageIO.Wrap.Periodic.value
    MIRROR = OpenImageIO.Wrap.Mirror.value

    @property
    def wrap(self) -> OpenImageIO.Wrap:
        """OpenImageIO wrap mode of the border."""
        return OpenImageIO.Wrap(self.value)


class Join(Enum):
    """Smooth boolean of two regions, valued by signs and width Math operation."""

    _value_: tuple[float, float, "rna_enums.NodeMathItems | None"]
    UNION = (1.0, 1.0, "MAXIMUM")
    DIFFERENCE = (-1.0, 1.0, None)
    INTERSECTION = (-1.0, -1.0, "MINIMUM")


class MaskOperation(Enum):
    """Join of a key with the coverage of the masks before it, clamped to unit coverage."""

    _value_: "rna_enums.NodeMathItems"
    ADD = "MAXIMUM"
    SUBTRACT = "SUBTRACT"
    MULTIPLY = "MULTIPLY"


# --- [CONSTANTS] ------------------------------------------------------------------------

# --- [COORDINATES]

BORDERS: Final = MenuItems.of(Border)
PIN_ROWS: Final = tuple(Socket(key=key, kind=bpy.types.NodeSocketVector, description="Corner pin homography row") for key in ("first", "second", "third"))

# --- [SHAPES]

WAVE_PROFILE: Final = Descriptor.of(bpy.types.ShaderNodeTexWave, ("wave_profile",), bpy.types.EnumProperty).prop
PROFILE_SOCKET: Final = Socket(
    key="profile", kind=bpy.types.NodeSocketMenu, description="Periodic profile of each cycle", default_value=WAVE_PROFILE.enum_items[WAVE_PROFILE.default].name, items=MenuItems.of(WAVE_PROFILE).items
)
STEPS_SOCKET: Final = Socket(key="steps", kind=bpy.types.NodeSocketInt, description="Levels each cycle holds past its first, continuous at 0 and a square wave at 1 over Saw", min_value=0)
PROFILE: Final = Interface(inputs=(PROFILE_SOCKET, STEPS_SOCKET))

# --- [MASKS]

KEY: Final = Socket(key="key", kind=bpy.types.NodeSocketFloat)
LUMINANCE: Final = Socket(key="luminance", kind=bpy.types.NodeSocketFloat)
OPERATIONS: Final = MenuItems.of(MaskOperation)
BOX_ITEM: Final = MenuItem(name="Box")
ELLIPSE_ITEM: Final = MenuItem(name="Ellipse")
OUTLINES: Final = MenuItems(items=(BOX_ITEM, ELLIPSE_ITEM))
ALPHA_ITEM: Final = MenuItem(name="Alpha")
LUMINOUS_ITEM: Final = MenuItem(name="Luminance")
CHANNELS: Final = MenuItems(items=(ALPHA_ITEM, LUMINOUS_ITEM))
SHAPED_ITEM: Final = MenuItem(name="Shape", description="Box or ellipse with feathered edge")
QUALIFIED_ITEM: Final = MenuItem(name="Qualifier", description="Pixels selected by HSY hue, saturation, and luminance")
TRANSITIONED_ITEM: Final = MenuItem(name="Transition", description="Spatial wipe revealing a layer as completion rises")

OUTLINE_SOCKET: Final = Socket(key="outline", kind=bpy.types.NodeSocketMenu, description="Box or ellipse", default_value=ELLIPSE_ITEM.name, items=OUTLINES.items)
POSITION_SOCKET: Final = Socket(key="position", kind=bpy.types.NodeSocketVector2D, description="Center in frame fractions", default_value=(0.5, 0.5))
SIZE_SOCKET: Final = Socket(key="size", kind=bpy.types.NodeSocketVectorXYZ2D, description="Half extents over greater frame side", default_value=(0.1, 0.05))
ROTATION_SOCKET: Final = Socket(key="rotation", kind=bpy.types.NodeSocketFloatAngle, description="Turn about center")
FEATHER_SOCKET: Final = Socket(key="feather", kind=bpy.types.NodeSocketFloat, description="Edge blur radius over greater frame side", min_value=0.0)
SHAPE: Final = Interface(inputs=(OUTLINE_SOCKET, POSITION_SOCKET, SIZE_SOCKET, ROTATION_SOCKET, FEATHER_SOCKET))

LOW_SOCKET: Final = Socket(key="low", kind=bpy.types.NodeSocketFloat, description="Lower bound of full selection")
HIGH_SOCKET: Final = Socket(key="high", kind=bpy.types.NodeSocketFloat, description="Upper bound of full selection")
RAMP_SOCKET: Final = Socket(key="softness", kind=bpy.types.NodeSocketFloat, description="Ramp width beyond each bound", min_value=0.0)
BAND_INTERFACE: Final = Interface(inputs=(LOW_SOCKET, HIGH_SOCKET, RAMP_SOCKET))
HUE_PANEL: Final = InterfacePanel.of(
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
)
SATURATION_PANEL: Final = InterfacePanel.of(
    "saturation", BAND_INTERFACE.defaulted({LOW_SOCKET.key: 0.2, HIGH_SOCKET.key: 1.0, RAMP_SOCKET.key: 0.1}), description="HSY saturation range", toggle=Some(False)
)
LUMINANCE_BAND_PANEL: Final = InterfacePanel.of(
    "luminance", BAND_INTERFACE.defaulted({LOW_SOCKET.key: -2.0, HIGH_SOCKET.key: 2.0, RAMP_SOCKET.key: 1.0}), description="HSY luminance in LIN-wrapped stops from gray", toggle=Some(False)
)
QUALIFIER: Final = Interface(panels=(HUE_PANEL, SATURATION_PANEL, LUMINANCE_BAND_PANEL))

COMPLETION_SOCKET: Final = Socket(key="completion", kind=bpy.types.NodeSocketFloatFactor, description="Travel share, 0 hidden and 1 shown", default_value=0.5)
ANGLE_SOCKET: Final = Socket(key="angle", kind=bpy.types.NodeSocketFloatAngle, description="Travel direction, 0 running left to right")
SOFTNESS_SOCKET: Final = Socket(key="softness", kind=bpy.types.NodeSocketFloatFactor, description="Edge ramp width over travel", default_value=0.1)
TRANSITION: Final = Interface(inputs=(COMPLETION_SOCKET, ANGLE_SOCKET, SOFTNESS_SOCKET))

HIGHLIGHTS: Final = Interface(
    inputs=(
        Socket(key="threshold", kind=StockInput(node=bpy.types.CompositorNodeGlare, input="Highlights Threshold")),
        Socket(key="smoothness", kind=StockInput(node=bpy.types.CompositorNodeGlare, input="Highlights Smoothness")),
    )
)

KEY_INTERFACES: Final = MappingProxyType({SHAPED_ITEM: SHAPE, QUALIFIED_ITEM: QUALIFIER, TRANSITIONED_ITEM: TRANSITION})
KEYS: Final = MenuItems(items=tuple(KEY_INTERFACES))
CHOICE_SOCKET: Final = Socket(key="key", kind=bpy.types.NodeSocketMenu, description="Shape, qualifier, or transition", default_value=SHAPED_ITEM.name, items=KEYS.items)
OPERATION_SOCKET: Final = Socket(key="operation", kind=bpy.types.NodeSocketMenu, description="Join with the masks before it", default_value=MenuItem.of(MaskOperation.ADD).name, items=OPERATIONS.items)
INVERT_SOCKET: Final = Socket(key="invert", kind=bpy.types.NodeSocketBool, description="Select key complement")
MASK: Final = Interface(
    inputs=(CHOICE_SOCKET, OPERATION_SOCKET, INVERT_SOCKET),
    panels=tuple(InterfacePanel.of(item_key(CHOICE_SOCKET.key, item.name.lower()), interface, name=item.name, description=item.description) for item, interface in KEY_INTERFACES.items()),
)
CHANNEL_SOCKET: Final = Socket(key="channel", kind=bpy.types.NodeSocketMenu, description="Coverage channel of the layer beneath", default_value=ALPHA_ITEM.name, items=CHANNELS.items)
COMPLEMENT_SOCKET: Final = Socket(key="invert", kind=bpy.types.NodeSocketBool, description="Read channel complement")
TRACK_MATTE: Final = Interface(inputs=(CHANNEL_SOCKET, COMPLEMENT_SOCKET))
COVERAGE_SOCKET: Final = Socket(key="coverage", kind=bpy.types.NodeSocketFloat)
ASPECT_SOCKET: Final = Socket(key="aspect", kind=bpy.types.NodeSocketFloat)
SCALE_SOCKET: Final = Socket(key="scale", kind=bpy.types.NodeSocketFloat)
FRAMED_SOCKETS: Final = (COLOR_INPUT, ASPECT_SOCKET, SCALE_SOCKET)
RUNNING_SOCKET: Final = Socket(key="running", kind=bpy.types.NodeSocketFloat)

BLEND: Final[Key] = "blend"
MASKS_KEY: Final[Key] = "masks"
FORMULAS: Final = Descriptor.of(bpy.types.ShaderNodeMix, ("blend_type",), bpy.types.EnumProperty).prop
MODES: Final = MenuItems.of(FORMULAS)
MODE: Final = Socket(key="mode", name="Blend", kind=bpy.types.NodeSocketMenu, description="Mix node formula mixing result with base", default_value=FORMULAS.enum_items["MIX"].name, items=MODES.items)
OPACITY: Final = Socket(key="opacity", kind=bpy.types.NodeSocketFloatFactor, description="Share of result mixed over base", default_value=1.0)
MIX_BASE: Final = Socket(key="base", kind=bpy.types.NodeSocketColor)
MIX_RESULT: Final = Socket(key="result", kind=bpy.types.NodeSocketColor)
MIX_WEIGHT: Final = msgspec.structs.replace(OPACITY, key="weight")

# --- [MODELS] ---------------------------------------------------------------------------

# --- [COORDINATE_MODELS]


class PixelGrid(msgspec.Struct, frozen=True, kw_only=True):
    """Data-window UV centers and steps, displayed pixel centers, single-value window offset, and displayed sides in pixels."""

    base: Expr
    inverse: Expr
    point: Expr
    offset: Expr
    sides: Expr

    @classmethod
    def of(cls, image: Scalar, /) -> Self:
        """Builds the grid over an image's realized data window."""
        realized = Expr(kind=bpy.types.CompositorNodeBlur, inputs=(("Image", image),), socket="Image", socket_type=bpy.types.NodeSocketColor)
        pixel = Expr(kind=bpy.types.CompositorNodeImageCoordinates, inputs=(("Image", realized),), socket="Pixel", socket_type=bpy.types.NodeSocketVector)
        lowest = tuple(Expr(kind=bpy.types.CompositorNodeLevels, inputs=(("Image", pixel), ("Channel", channel)), socket="Minimum") for channel in ("Red", "Green"))
        centre, offset, inverse = vector("ADD", pixel, (0.5, 0.5, 0.0)), xyz(*lowest), vector("DIVIDE", (1.0, 1.0, 0.0), dimensions(image))
        sides = Expr(
            kind=bpy.types.CompositorNodeRelativeToPixel,
            inputs=(("Image", image), ("Float Value", 1.0)),
            members={"data_type": "FLOAT", "reference_dimension": "PER_DIMENSION"},
            socket="Vector Value",
            socket_type=bpy.types.NodeSocketVector,
        )
        return cls(base=vector("MULTIPLY_ADD", vector("SUBTRACT", centre, offset), inverse, (0.0, 0.0, 1.0)), inverse=inverse, point=centre, offset=offset, sides=sides)

    def at(self, offset: Scalar | tuple[float, ...], scale: Scalar | tuple[float, ...]) -> Expr:
        """Builds Map UV coordinate `offset * scale + base`."""
        return vector("MULTIPLY_ADD", offset, scale, self.base)


class FrameSpace(msgspec.Struct, frozen=True, kw_only=True):
    """Source camera frame in displayed greater-side shares, frame fractions, pixels, and Map UV placement."""

    point: Expr
    extent: Expr
    greater: Expr
    fraction: Expr
    scale: Expr
    uv_scale: Expr
    margin: Expr

    @classmethod
    def of(cls, source: Scalar, aspect: Scalar, scale: Scalar = 1.0, /) -> Self:
        """Builds positions of the camera frame centered in a source."""
        grid_space = PixelGrid.of(source)
        axes = xyz(aspect, 1.0)
        margin = math("MULTIPLY_ADD", scale, -0.5, 0.5)
        camera, offset = vector("SCALE", grid_space.sides, scale), vector("SCALE", grid_space.sides, margin)
        sized = vector("MULTIPLY", camera, axes)
        greater = math("MAXIMUM", sized["X"], sized["Y"])
        point, extent = vector("DIVIDE", vector("MULTIPLY", vector("SUBTRACT", grid_space.point, offset), axes), greater), vector("DIVIDE", sized, greater)
        return cls(
            point=point,
            extent=extent,
            greater=greater,
            fraction=vector("DIVIDE", point, extent),
            scale=vector("DIVIDE", greater, axes),
            uv_scale=vector("MULTIPLY", camera, grid_space.inverse),
            margin=vector("MULTIPLY_ADD", vector("SUBTRACT", offset, grid_space.offset), grid_space.inverse, (0.0, 0.0, 1.0)),
        )

    def sampled(self, fraction: Scalar) -> Expr:
        """Maps camera frame fractions from the bottom-left corner to the Map UV coordinate of the source, coverage 1 in Z."""
        return vector("MULTIPLY_ADD", fraction, self.uv_scale, self.margin)

    def covered(self, position: Expr) -> Expr:
        """Maps camera frame fractions to the Map UV coordinate keeping their geometric coverage in Z."""
        uv = self.sampled(position)
        return xyz(uv["X"], uv["Y"], position["Z"])

    def from_uv(self, uv: Scalar | tuple[float, ...]) -> Expr:
        """Maps a Map UV coordinate of the source back to camera frame fractions with unit coverage in Z."""
        return vector("ADD", vector("DIVIDE", vector("SUBTRACT", uv, self.margin), self.uv_scale), (0.0, 0.0, 1.0))

    def pixels(self, length: Scalar) -> Expr:
        """Converts a length over the greater frame side to stored X pixels."""
        return math("MULTIPLY", length, self.scale["X"])

    def pixel_size(self, length: Scalar | tuple[float, ...]) -> Expr:
        """Converts a length or 2D size over the greater frame side to stored pixels per axis."""
        return vector("MULTIPLY", length, self.scale)

    def placement(self, position: Scalar | tuple[float, ...], rotation: Scalar, scale: Scalar | tuple[float, ...], skew: Scalar | tuple[float, ...], pivot: Scalar | tuple[float, ...]) -> Expr:
        """Builds scale, X and Y shear, and rotation about pivot, then translation."""
        pivot_point = vector("MULTIPLY", pivot, self.extent)
        scale_x, scale_y, skew_x, skew_y = (
            term[axis] if isinstance(term, Expr) else Expr(kind=bpy.types.ShaderNodeSeparateXYZ, inputs=(("Vector", term),), socket=axis) for term in (scale, skew) for axis in AXES[:2]
        )
        horizontal, vertical = matrix({(1, 2): math("TANGENT", skew_x)}), matrix({(2, 1): math("TANGENT", skew_y)})
        turn = transform("Rotation", Expr(kind=bpy.types.FunctionNodeEulerToRotation, inputs=(("Euler", xyz(z=rotation)),), socket="Rotation"))
        linear_part = composed(turn, composed(vertical, composed(horizontal, transform("Scale", xyz(scale_x, scale_y, 1.0)))))
        shift = vector("SUBTRACT", vector("MULTIPLY_ADD", position, self.extent, pivot_point), transformed(pivot_point, linear_part, kind=bpy.types.FunctionNodeTransformDirection))
        return composed(transform("Translation", shift), linear_part)

    def placed(self, source: Scalar, forward: Expr) -> Expr:
        """Places the displayed rectangle through rotate, scale, rotate, and translate nodes of the matrix's SVD."""
        basis = transform("Scale", xyz(self.scale["X"], self.scale["Y"], 1.0))
        pixel = composed(basis, composed(forward, inverted(basis)))
        planar = matrix({
            **{
                (row, column): cell_value
                for column in range(1, 3)
                for row in range(1, 3)
                for cell_value in (Expr(kind=bpy.types.FunctionNodeSeparateMatrix, inputs=(("Matrix", pixel),), socket=f"Column {column} Row {row}"),)
            },
            (3, 3): 0.0,
        })
        decomposed = Expr(kind=bpy.types.FunctionNodeMatrixSVD, inputs=(("Matrix", planar),), socket="S", socket_type=bpy.types.NodeSocketVector)
        reflection = math("SIGN", Expr(kind=bpy.types.FunctionNodeMatrixDeterminant, inputs=(("Matrix", pixel),), socket="Determinant"))
        center = vector("SCALE", self.extent, 0.5)
        location = dimensions(source).at("Location", bpy.types.NodeSocketVector)

        def rotated_image(image: Expr, side: Literal["U", "V"], direction: float) -> Expr:
            factor = decomposed.at(side, bpy.types.NodeSocketMatrix)
            c21 = Expr(kind=bpy.types.FunctionNodeSeparateMatrix, inputs=(("Matrix", factor),), socket="Column 1 Row 2")
            c11 = Expr(kind=bpy.types.FunctionNodeSeparateMatrix, inputs=(("Matrix", factor),), socket="Column 1 Row 1")
            angle = math("ARCTAN2", c21, c11) * direction
            return Expr(kind=bpy.types.CompositorNodeRotate, inputs=(("Image", image), ("Angle", angle)), socket="Image", socket_type=bpy.types.NodeSocketColor)

        def translated(image: Scalar, offset: Expr) -> Expr:
            return Expr(kind=bpy.types.CompositorNodeTranslate, inputs=(("Image", image), ("X", offset["X"]), ("Y", offset["Y"])), socket="Image", socket_type=bpy.types.NodeSocketColor)

        unrotated = rotated_image(translated(source, vector("SCALE", location, -1.0)), "V", -1.0)
        stretched = Expr(
            kind=bpy.types.CompositorNodeScale, inputs=(("Image", unrotated), ("X", decomposed["X"]), ("Y", decomposed["Y"] * reflection)), socket="Image", socket_type=bpy.types.NodeSocketColor
        )
        shifted = vector("MULTIPLY_ADD", vector("SUBTRACT", transformed(center, forward), center), self.scale, location)
        image = translated(rotated_image(stretched, "U", 1.0), shifted)
        return switched(inverted(pixel).at("Invertible", bpy.types.NodeSocketBool), (0.0, 0.0, 0.0, 0.0), image)


# --- [SHAPE_MODELS]


class Bounded(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Signed region distance in greater-side frame shares, negative inside, and the region's local narrowest width."""

    distance: Expr
    width: Expr

    @classmethod
    def of(cls, packed: Expr) -> Self:
        """Reads the pair a `packed` vector holds."""
        return cls(distance=packed["X"], width=packed["Y"])

    @property
    def packed(self) -> Expr:
        """Distance in X and width in Y of one vector."""
        return xyz(self.distance, self.width)

    def nearer(self, other: Self) -> Self:
        """Keeps per pixel whichever field lies nearer, with its width."""
        closer = other.distance < self.distance
        return type(self)(distance=where(closer, other.distance, self.distance), width=where(closer, other.width, self.width))

    def joined(self, other: Self, seam: Expr, join: Join) -> Self:
        """Joins both regions through a quadratic smooth minimum of the signed fields."""
        outer, inner, widest_op = join.value
        left, right = self.distance * outer, other.distance * inner
        overlap = math("MAXIMUM", seam - abs(left - right), 0.0)
        width = option.of_optional(widest_op).map(lambda operation: math(operation, self.width, other.width)).default_value(self.width)
        return type(self)(distance=(math("MINIMUM", left, right) - overlap * overlap / (seam * 4.0)) * outer, width=width)

    def morphed(self, other: Self, share: Scalar) -> Self:
        """Blends this field toward the other by `share`."""
        return type(self)(distance=mixed(share, self.distance, other.distance), width=mixed(share, self.width, other.width))

    def ring(self, thickness: Expr) -> Self:
        """Band inside the boundary `thickness` times a quarter of the narrowest width deep."""
        half = self.width * thickness * 0.25
        return type(self)(distance=abs(self.distance + half) - half, width=half * 2.0)


# --- [MASK_MODELS]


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


# --- [BASIS_MODELS]


class Perlin(Case, frozen=True, kw_only=True):
    """Fractal Perlin noise over greater frame sides cut to a density."""

    texture: textures.Noise = textures.Noise(noise_dimensions="4D", scale=1.0)
    stretch: Annotated[Positive, msgspec.Meta(description="Feature height over width")] = 1.0
    cut: textures.MapRange = textures.MapRange()


class Voronoi(Case, frozen=True, kw_only=True):
    """Cellular distances over greater frame sides cut to a density."""

    texture: textures.Voronoi = textures.Voronoi(voronoi_dimensions="4D", normalize=True, scale=10.0)
    cell_color: Annotated[bool, msgspec.Meta(description="Cell red sets tone, green scales density")] = False
    cut: textures.MapRange = textures.MapRange(interpolation_type="SMOOTHSTEP")

    @property
    def feature_cells(self) -> textures.Voronoi:
        """Cells whose `Color` belongs to the nearest feature, F1 Euclidean cells where the feature holds no `Color` output."""
        return msgspec.structs.replace(self.texture, feature="F1", distance="EUCLIDEAN") if self.texture.feature in {"DISTANCE_TO_EDGE", "N_SPHERE_RADIUS"} else self.texture


class Wave(Case, frozen=True, kw_only=True):
    """Bands or rings of a periodic profile over greater frame sides cut to a density."""

    texture: textures.Wave = textures.Wave(rings_direction="Z", scale=pi)
    cut: textures.MapRange = textures.MapRange(interpolation_type="SMOOTHSTEP")


class Gabor(Case, frozen=True, kw_only=True):
    """Sparse windowed oscillations over greater frame sides cut to a density."""

    texture: textures.Gabor = textures.Gabor(gabor_type="3D", scale=10.0)
    cut: textures.MapRange = textures.MapRange(interpolation_type="SMOOTHSTEP")


class Magic(Case, frozen=True, kw_only=True):
    """Nested trigonometric turbulence over greater frame sides cut to a density."""

    texture: textures.Magic = textures.Magic(scale=10.0)
    cut: textures.MapRange = textures.MapRange(interpolation_type="SMOOTHSTEP")


class White(Case, frozen=True, kw_only=True):
    """Constant random values on lattice cells cut to a density."""

    texture: textures.WhiteNoise = textures.WhiteNoise(noise_dimensions="4D")
    spacing: Annotated[Positive, msgspec.Meta(description="Cell width over greater frame side")] = 0.1
    cut: textures.MapRange = textures.MapRange(interpolation_type="SMOOTHSTEP")


BASIS_KINDS: Final = get_args(Basis.__value__)
TEXTURE_SOCKET: Final = Socket(key="texture", kind=bpy.types.NodeSocketMenu, description="Texture case", items=MenuItems.of(Basis).items)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [FRAMES]


def dimensions(image: Scalar) -> Expr:
    """Data-window size of an image in pixels."""
    return Expr(kind=bpy.types.CompositorNodeImageInfo, inputs=(("Image", image),), socket="Dimensions", socket_type=bpy.types.NodeSocketVector)


def shorter(extent: Expr) -> Expr:
    """Builds smaller side of 2D extent."""
    return math("MINIMUM", extent["X"], extent["Y"])


def pin_rows(homography: Option[Homography]) -> dict[Key, Value]:
    """Returns the `PIN_ROWS` values of the homography taking the unit plane onto an image quad, the identity rows without one."""
    rows = homography.map(lambda found: found.matrix).default_with(lambda: numpy.eye(3)).tolist()
    return {socket.key: tuple(row) for socket, row in zip(PIN_ROWS, rows, strict=True)}


def pinned(fraction: Expr, rows: tuple[Expr, Expr, Expr], *, forward: bool) -> Expr:
    """Maps camera frame fractions through a corner pin homography, coverage in Z kept where the position faces the plane."""
    homography = matrix({(row, column): held[axis] for row, held in zip((1, 2, 4), rows) for column, axis in zip((1, 2, 4), AXES)})
    mapping = homography if forward else inverted(homography)
    planar = vector("MULTIPLY", fraction, (1.0, 1.0, 0.0))
    c41 = Expr(kind=bpy.types.FunctionNodeSeparateMatrix, inputs=(("Matrix", mapping),), socket="Column 1 Row 4")
    c42 = Expr(kind=bpy.types.FunctionNodeSeparateMatrix, inputs=(("Matrix", mapping),), socket="Column 2 Row 4")
    c44 = Expr(kind=bpy.types.FunctionNodeSeparateMatrix, inputs=(("Matrix", mapping),), socket="Column 4 Row 4")
    front = vector("DOT_PRODUCT", xyz(c41, c42, c44), vector("ADD", planar, (0.0, 0.0, 1.0))) > 0.0
    position = where(front, transformed(planar, mapping, kind=bpy.types.FunctionNodeProjectPoint), (0.0, 0.0, 0.0))
    return vector("MULTIPLY_ADD", (0.0, 0.0, 1.0), fraction["Z"] * front, position)


def uv_mapped(image: Term, uv: Term, *, interpolation: Term = "Bilinear", extension: tuple[Term, Term] = ("Clip", "Clip"), socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketColor) -> Expr:
    """Samples an image at Map UV positions under one interpolation and each axis' extension."""
    inputs = (("Image", image), ("UV", uv), ("Interpolation", interpolation), ("Extension X", extension[0]), ("Extension Y", extension[1]))
    return Expr(kind=bpy.types.CompositorNodeMapUV, inputs=inputs, socket="Image", socket_type=socket_type)


def folded(border: Border | Scalar, coordinate: Expr, /) -> tuple[Expr, Expr | float]:
    """Folds a coordinate into the unit interval under a border, with coverage for black borders."""
    clamped = Expr(kind=bpy.types.ShaderNodeClamp, inputs=(("Value", coordinate),), socket="Result")
    inside = (1.0 - (coordinate < 0.0)) * (1.0 - (coordinate > 1.0))
    folds = {Border.BLACK: clamped, Border.CLAMP: clamped, Border.PERIODIC: math("FRACT", coordinate), Border.MIRROR: math("PINGPONG", coordinate, 1.0)}
    match border:
        case Border.BLACK:
            return clamped, inside
        case Border():
            return folds[border], 1.0
        case selector:
            fold = menu(selector, {MenuItem.of(member): held for member, held in folds.items()})
            return fold, switched(fold.at(MenuItem.of(Border.BLACK).name), 1.0, inside)


def extended(source: Scalar, uv: Expr, borders: Border | Scalar | tuple[Border | Scalar, Border | Scalar], *, clipped: bool, interpolation: Term = "Bilinear") -> Expr:
    """Samples source at Map UV positions past its edges under `Border`s."""
    sides = dimensions(source)
    native = {Border.BLACK: "Extend" if clipped else "Clip", Border.CLAMP: "Extend", Border.PERIODIC: "Repeat", Border.MIRROR: "Extend"}

    def switch(border: Border | Scalar) -> Border | Expr:
        match border:
            case Border():
                return border
            case selector:
                return menu(selector, {MenuItem.of(member): native[member] for member in Border}, socket_type=Some(bpy.types.NodeSocketMenu))

    def axis(name: Literal["X", "Y"], choice: Border | Expr) -> tuple[Expr, Expr | float, Term]:
        coordinate = uv[name]
        mirrored = math("PINGPONG", coordinate, 1.0)
        edge_fade = math("MULTIPLY_ADD", math("MINIMUM", coordinate, 1.0 - coordinate), sides[name], 0.5, clamp=True)
        match choice:
            case Border() as border:
                return (mirrored if border is Border.MIRROR else coordinate), (edge_fade if border is Border.BLACK else 1.0), native[border]
            case mode:
                return switched(mode.at(MenuItem.of(Border.MIRROR).name), coordinate, mirrored), switched(mode.at(MenuItem.of(Border.BLACK).name), 1.0, edge_fade), mode

    match borders:
        case Border() | Expr() | End() | float() | int() as border:
            horizontal = vertical = switch(border)
        case across, up:
            horizontal, vertical = switch(across), switch(up)
    (x, x_coverage, x_extension), (y, y_coverage, y_extension) = axis("X", horizontal), axis("Y", vertical)
    image, cov = uv_mapped(source, xyz(x, y, uv["Z"]), interpolation=interpolation, extension=(x_extension, y_extension)), x_coverage * y_coverage
    return with_alpha(image, cov, masked=True) if clipped and isinstance(cov, Expr) else image


# --- [SDF_PRIMITIVES]


def rotated(direction: Expr, angle: Scalar, *, axis: Literal["X_AXIS", "Y_AXIS", "Z_AXIS"] = "Z_AXIS", inverted: bool = False) -> Expr:
    """Turns a vector about one axis through Vector Rotate, clockwise when inverted."""
    return Expr(
        kind=bpy.types.ShaderNodeVectorRotate,
        inputs=(("Vector", direction), ("Angle", angle)),
        members={"rotation_type": axis, "invert": inverted},
        socket="Vector",
        socket_type=bpy.types.NodeSocketVector,
    )


def turned(frame: FrameSpace, origin: Expr, angle: Scalar) -> Expr:
    """Returns the frame position about an origin in frame fractions, turned back through angle."""
    return rotated(frame.point - origin * frame.extent, angle, inverted=True)


def box(point: Expr, width: Expr, height: Expr, roundness: Expr) -> Bounded:
    """Rounded box of full sides, corner radius over the shorter half side."""
    narrow = math("MINIMUM", width, height)
    radius = narrow * roundness * 0.5
    corner = abs(point) - (xyz(width, height) * 0.5 - radius * (1.0, 1.0, 0.0))
    inside = math("MINIMUM", math("MAXIMUM", corner["X"], corner["Y"]), 0.0)
    return Bounded(distance=vector("LENGTH", vector("MAXIMUM", corner, (0.0, 0.0, 0.0))) + inside - radius, width=narrow)


def stroke(point: Expr, start: Expr, end: Expr, first: Scalar, last: Scalar) -> Bounded:
    """Segment from start to end with its radius interpolated from `first` to `last`."""
    chord = end - start
    fraction = math("DIVIDE", vector("DOT_PRODUCT", point - start, chord), vector("DOT_PRODUCT", chord, chord), clamp=True)
    radius = mixed(fraction, first, last)
    return Bounded(distance=vector("LENGTH", point - (start + vector("SCALE", chord, fraction))) - radius, width=radius * 2.0)


def ellipse(point: Expr, width: Expr, height: Expr, exponent: Expr) -> Bounded:
    """Superellipse inside full sides, a diamond at exponent 1 and an ellipse at 2."""
    half = xyz(width, height) * 0.5
    normalized = abs(point / half)
    powers = normalized**exponent
    level = (powers["X"] + powers["Y"]) ** (1.0 / exponent)
    slope = vector("LENGTH", normalized ** (exponent - 1.0) / half * level ** (1.0 - exponent))
    narrow = math("MINIMUM", width, height)
    centered = equal(vector("LENGTH", point), 0.0)
    return Bounded(distance=where(centered, narrow * -0.5, (level - 1.0) / slope), width=narrow)


def cross(point: Expr, length: Expr, thickness: Expr, aspect: Expr, roundness: Expr) -> Bounded:
    """Plus sign of two rounded bars, horizontal arms `aspect` times the vertical."""
    across, up = box(point, length * aspect, length * thickness, roundness), box(point, length * thickness, length, roundness)
    return Bounded(distance=math("MINIMUM", across.distance, up.distance), width=math("MAXIMUM", across.width, up.width))


def triangle(point: Expr, a: Expr, b: Expr, c: Expr, roundness: Expr) -> Bounded:
    """Triangle of three vertices rounded toward its incenter by a share of the incircle radius."""
    corners = (a, b, c)
    lengths = tuple(vector("DISTANCE", corners[(index + 1) % 3], corners[(index + 2) % 3]) for index in range(3))
    doubled_area = vector("LENGTH", vector("CROSS_PRODUCT", b - a, c - a))
    perimeter = sum(lengths[1:], lengths[0])
    weighted = tuple(vector("SCALE", corner, length) for corner, length in zip(corners, lengths))
    center = sum(weighted[1:], weighted[0]) / perimeter
    share = switched(doubled_area > 0.0, 0.0, roundness)
    incircle = doubled_area / perimeter
    vertices = tuple(mixed(share, corner, center) for corner in corners)
    edges = tuple(zip(vertices, (*vertices[1:], vertices[0])))

    def crossing(start: Expr, end: Expr) -> Expr:
        straddled = abs((start["Y"] > point["Y"]) - (end["Y"] > point["Y"]))
        return straddled * (point["X"] < math("MULTIPLY_ADD", (point["Y"] - start["Y"]) / (end["Y"] - start["Y"]), end["X"] - start["X"], start["X"]))

    nearest = functools.reduce(lambda held, distance: math("MINIMUM", held, distance), (stroke(point, start, end, 0.0, 0.0).distance for start, end in edges))
    first, *rest = starmap(crossing, edges)
    return Bounded(distance=where(sum(rest, first) % 2.0, -nearest, nearest) - incircle * roundness, width=incircle * 2.0)


def polygon(point: Expr, radius: Expr, sides: Scalar, inset: Expr, roundness: Expr) -> Bounded:
    """Regular polygon of `sides` outer vertices, midpoints pulled toward center into a star by `inset`."""
    rounding = radius * roundness
    outer = radius - rounding
    sector = math("DIVIDE", pi, sides)
    inner = outer * (1.0 - inset) * math("COSINE", sector)
    turn = abs(math("FLOORED_MODULO", math("ARCTAN2", point["X"], point["Y"]) + sector, sector * 2.0) - sector)
    folded_point = vector("SCALE", xyz(math("SINE", turn), math("COSINE", turn)), vector("LENGTH", point))
    tip, edge_pt = xyz(0.0, outer), vector("SCALE", xyz(math("SINE", sector), math("COSINE", sector)), inner)
    chord = edge_pt - tip
    distance = stroke(folded_point, tip, edge_pt, 0.0, 0.0).distance
    return Bounded(distance=where(chord["X"] * (folded_point["Y"] - outer) - chord["Y"] * folded_point["X"] < 0.0, -distance, distance) - rounding, width=(inner + rounding) * 2.0)


def heart(point: Expr, height: Expr) -> Bounded:
    """Heart of a tip-to-lobe height centered on the point's origin."""
    lobe = 2.0**0.5 / 4.0
    span = 0.75 + lobe
    scale = height / span
    located = point / scale + (0.0, span / 2.0, 0.0)
    folded_pt = xyz(abs(located["X"]), located["Y"])
    total = folded_pt["X"] + folded_pt["Y"]
    tip = vector("LENGTH", folded_pt - math("MAXIMUM", total, 0.0) * 0.5 * (1.0, 1.0, 0.0))
    lower = math("MINIMUM", vector("LENGTH", folded_pt - (0.0, 1.0, 0.0)), tip) * math("SIGN", folded_pt["X"] - folded_pt["Y"])
    return Bounded(distance=where(total > 1.0, vector("LENGTH", folded_pt - (0.25, 0.75, 0.0)) - lobe, lower) * scale, width=height)


def line(point: Expr, length: Expr, thickness: Expr, start: Expr, end: Expr) -> Bounded:
    """Round-capped horizontal line drawn between two shares of a centered length."""
    first, last = xyz((math("MINIMUM", start, end) - 0.5) * length), xyz((math("MAXIMUM", start, end) - 0.5) * length)
    return stroke(point, first, last, thickness * 0.5, thickness * 0.5)


def lattice(point: Expr, width: Expr, height: Expr, offset: Expr, thickness: Expr) -> tuple[Expr, Expr]:
    """Returns mortar distance and integer cell coordinate of a lattice, every second course shifted by `offset` cells."""
    course = math("FLOOR", point["Y"] / height) % 2.0
    parameter = xyz((point["X"] - course * offset * width) / width, point["Y"] / height)
    fraction = vector("FRACTION", parameter)
    distances = vector("MINIMUM", fraction, (1.0, 1.0, 0.0) - fraction) * xyz(width, height)
    return math("MULTIPLY_ADD", thickness, -0.5, math("MINIMUM", distances["X"], distances["Y"])), vector("FLOOR", parameter)


def grid(point: Expr, width: Expr, height: Expr, thickness: Expr, offset: Expr) -> Bounded:
    """Lattice lines of a line thickness through the point's origin."""
    return Bounded(distance=lattice(point, width, height, offset, thickness)[0], width=thickness)


def coverage(distance: Scalar, width: Option[Scalar], softness: Scalar, pixel: Scalar, growth: Scalar = 0.0) -> Expr:
    """Builds grown distance-ramp coverage, width-capped when bounded."""
    span = math("ADD", softness, pixel)
    ramp = math("SUBTRACT", 0.5, math("SUBTRACT", distance, growth) / span, clamp=True)
    return width.map(lambda bound: math("MINIMUM", ramp, math("MULTIPLY_ADD", growth, 2.0, bound) / span)).default_value(ramp)


# --- [GRADIENTS]


def linear(local: Expr, length: Expr, sweep: Expr) -> Expr:
    """Parameter across X over `length`, swept back into chevrons along Y by `sweep`."""
    return (local["X"] - abs(local["Y"]) * sweep) / length


def radial(local: Expr, radius: Expr, aspect: Expr) -> Expr:
    """Parameter of elliptic rings reaching 1 at `radius`, horizontal radius `aspect` times the vertical."""
    return vector("LENGTH", local / xyz(aspect, 1.0)) / radius


def angular(local: Expr) -> Expr:
    """Parameter of one counterclockwise turn from +X."""
    return math("ARCTAN2", local["Y"], local["X"]) / tau


def diamond(local: Expr, radius: Expr) -> Expr:
    """Parameter of square rings standing on a corner, reaching 1 at `radius`."""
    folded_pt = abs(local)
    return (folded_pt["X"] + folded_pt["Y"]) / radius


def rectangular(local: Expr, width: Expr, height: Expr) -> Expr:
    """Parameter of rectangular rings reaching 1 at half extents `width` and `height`."""
    folded_pt = abs(local / xyz(width, height))
    return math("MAXIMUM", folded_pt["X"], folded_pt["Y"])


def profiled(read: Callable[[Socket], Expr], cycles: tuple[Expr, *tuple[Expr, ...]]) -> tuple[Expr, ...]:
    """Periodic profiles in [0, 1] at cycle coordinates, one period per unit, through one Menu Switch over `PROFILE`."""
    steps = read(STEPS_SOCKET)
    items = {item.identifier: MenuItem(name=item.name, description=item.description) for item in WAVE_PROFILE.enum_items}
    waves = menus(read(PROFILE_SOCKET), {items[profile]: tuple(periodic(profile, cycle, EXPRESSIONS) for cycle in cycles) for profile in get_args(WaveProfile.__value__)})
    return tuple(switched(steps, wave, math("MINIMUM", math("FLOOR", wave * (steps + 1.0)) / steps, 1.0)) for wave in waves)


# --- [MASKS_AND_BLENDS]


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


def highlight(source: Scalar, threshold: Scalar, smoothness: Scalar) -> Expr:
    """Unclamped scene-linear highlights of a source at full quality, read at the Glare node's `Highlights`."""
    return Expr(
        kind=bpy.types.CompositorNodeGlare,
        inputs=(("Image", source), ("Highlights Threshold", threshold), ("Highlights Smoothness", smoothness), ("Quality", "High")),
        socket="Highlights",
        socket_type=bpy.types.NodeSocketColor,
    )


def framed_key_group(key: Key, interface: Interface, body: Callable[[FrameSpace], Expr]) -> Outcome[NodeGroup]:
    """Builds a key group over the displayed frame of its image, its inputs after the frame heads."""
    framed = msgspec.structs.replace(interface, inputs=(*FRAMED_SOCKETS, *interface.inputs), outputs=(KEY,))
    return built(key, framed, {KEY.key: body(FrameSpace.of(*(input_socket(socket) for socket in FRAMED_SOCKETS)))}, bpy.types.CompositorNodeTree)


@functools.cache
def shape() -> Outcome[NodeGroup]:
    """Returns the rotated box and ellipse key group over the displayed frame."""

    def shaped(space: FrameSpace) -> Expr:
        extent = input_socket(SIZE_SOCKET)
        plane = turned(space, input_socket(POSITION_SOCKET), input_socket(ROTATION_SOCKET)) / extent
        folded_pt = abs(plane)
        inside = menu(input_socket(OUTLINE_SOCKET), {BOX_ITEM: math("MAXIMUM", folded_pt["X"], folded_pt["Y"]) < 1.0, ELLIPSE_ITEM: vector("DOT_PRODUCT", plane, plane) < 1.0}) * (
            shorter(extent) > 0.0
        )
        return Expr(kind=bpy.types.CompositorNodeBlur, inputs=(("Image", inside), ("Size", space.pixel_size(input_socket(FEATHER_SOCKET)))), socket="Image")

    return framed_key_group("shape", SHAPE, shaped)


def outlined(image: Term, aspect: Term, scale: Term, outer: Callable[[Socket], Term]) -> Outcome[Expr]:
    """Places the shape key group over the displayed frame of an image."""
    framed: dict[Key, Term] = {COLOR_INPUT.key: image, ASPECT_SOCKET.key: aspect, SCALE_SOCKET.key: scale}
    return shape().map(lambda group: placed(group, {**framed, **{socket.key: outer(socket) for socket in SHAPE.inputs}}, KEY.key))


@functools.cache
def wipe() -> Outcome[NodeGroup]:
    """Returns the corner-normalized wipe group, exact at both ends."""
    completion, angle, softness = input_socket(COMPLETION_SOCKET), input_socket(ANGLE_SOCKET), input_socket(SOFTNESS_SOCKET)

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
        center, width, softness = map(input_socket, HUE_PANEL.inputs)
        distance = pi - abs(abs(color["Red"] * tau - center) % tau - pi)
        keys = (
            (HUE_PANEL, edge(width * 0.5 - distance, softness)),
            (SATURATION_PANEL, band(color["Green"], *map(input_socket, SATURATION_PANEL.inputs))),
            (LUMINANCE_BAND_PANEL, band(logged["Blue"], *map(input_socket, LUMINANCE_BAND_PANEL.inputs))),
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
    selected = menu(input_socket(CHANNEL_SOCKET), {ALPHA_ITEM: image["Alpha"], LUMINOUS_ITEM: placed(luminance_node_group, {COLOR_INPUT.key: image}, LUMINANCE.key)})
    clamped = Expr(kind=bpy.types.ShaderNodeClamp, inputs=(("Value", selected), ("Min", 0.0), ("Max", 1.0)), socket="Result")
    interface = msgspec.structs.replace(TRACK_MATTE, inputs=(COLOR_INPUT, *TRACK_MATTE.inputs), outputs=(KEY,))
    return built("track_matte", interface, {KEY.key: abs(input_socket(COMPLEMENT_SOCKET) - clamped)}, bpy.types.CompositorNodeTree)


def mask(config: PyOpenColorIO.Config) -> Outcome[NodeGroup]:
    """Returns the group joining one mask's key onto the running coverage of the masks before it."""
    heads = (*FRAMED_SOCKETS, RUNNING_SOCKET)
    shared = frozenset(socket.key for socket in heads)
    groups_map: Mapping[MenuItem, Outcome[NodeGroup]] = {SHAPED_ITEM: shape(), QUALIFIED_ITEM: qualifier(config), TRANSITIONED_ITEM: wipe()}

    def placed_mask(item: MenuItem, group: NodeGroup) -> Expr:
        return placed(group, relayed(lambda key: group_input(key if key in shared else item_key(CHOICE_SOCKET.key, item.name.lower(), key)), group.interface), KEY.key)

    def keyed(groups: tuple[NodeGroup, ...]) -> Expr:
        key = abs(input_socket(INVERT_SOCKET) - menu(input_socket(CHOICE_SOCKET), {item: placed_mask(item, group) for item, group in zip(groups_map, groups, strict=True)}))
        joins = {MenuItem.of(operation): math(operation.value, input_socket(RUNNING_SOCKET), key, clamp=True) for operation in MaskOperation}
        return menu(input_socket(OPERATION_SOCKET), joins)

    interface = msgspec.structs.replace(MASK, inputs=(*heads, *MASK.inputs), outputs=(COVERAGE_SOCKET,))
    return accumulated(groups_map.values()).map(keyed).bind(lambda key: built("mask", interface, {COVERAGE_SOCKET.key: key}, bpy.types.CompositorNodeTree))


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
    first = menu(outer(item_key(1, OPERATION_SOCKET.key)), {MenuItem.of(operation): 0.0 if operation is MaskOperation.ADD else 1.0 for operation in MaskOperation}) if count else 0.0

    def chained(group: NodeGroup) -> Expr:
        def step(running: Term, index: int) -> Expr:
            held: dict[Key, Term] = {COLOR_INPUT.key: image, ASPECT_SOCKET.key: aspect, SCALE_SOCKET.key: scale, RUNNING_SOCKET.key: running}
            return placed(group, relayed(lambda key: held[key] if key in held else outer(item_key(index, key)), group.interface), COVERAGE_SOCKET.key)

        return functools.reduce(step, range(2, count + 1), step(first, 1))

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
        input_socket(MODE), {item: typed_mix(bpy.types.NodeSocketColor, 1.0, background, foreground, blend=formula.identifier) for formula, item in zip(FORMULAS.enum_items, MODES.items, strict=True)}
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


# --- [PROCEDURAL_BASES]


def cased[T: msgspec.Struct](kinds: tuple[type[T], ...], current: T) -> tuple[T, ...]:
    """Every case of a union in union order, the current case in its own place and every other at its defaults."""
    return tuple(current if isinstance(current, kind) else kind() for kind in kinds)


def bases(key: Key, selected_basis: Basis, description: str) -> InterfacePanel:
    """Basis panel at `key`: texture menu defaulting to `selected_basis`, then one panel per case holding its texture inputs, own fields, and density cut."""

    def panel(case: Basis) -> InterfacePanel:
        own = InterfacePanel.of(item_key(type(case)), case, name=MenuItem.of(type(case)).name)
        texture = InterfacePanel.of(item_key(type(case), type(case).texture), Interface(inputs=case.texture.sockets)).inputs
        cut = InterfacePanel.of(item_key(type(case), type(case).cut), Interface(inputs=case.cut.sockets), name="Density", description="Density the texture value maps to")
        return msgspec.structs.replace(own, inputs=(*texture, *own.inputs), panels=(cut,))

    menu_socket = msgspec.structs.replace(TEXTURE_SOCKET, default_value=MenuItem.of(type(selected_basis)).name)
    return InterfacePanel.of(key, Interface(inputs=(menu_socket,), panels=tuple(map(panel, cased(BASIS_KINDS, selected_basis)))), description=description)


def step_path_key(*path: PathStep) -> Key:
    """Joins panel/socket/key steps into a flat interface item key."""
    return item_key(*(step if isinstance(step, str) else step.key for step in path))


def based(values: Mapping[Key, Value], current: Basis, /, *path: PathStep) -> Outcome[Basis]:
    """Decodes the selected procedural texture basis case and its texture, cut, and field values from entry input values."""
    prefix = step_path_key(*path)
    menu_key = step_path_key(*path, TEXTURE_SOCKET)

    def pick_kind() -> Outcome[type[Basis]]:
        match values.get(menu_key):
            case str(name):
                return MenuItem.member(BASIS_KINDS, name).to_result_with(lambda: Fault.of(Reason.OUTSIDE, menu_key, name, member=", ".join(MenuItem.of(k).name for k in BASIS_KINDS)))
            case None:
                return Error(Fault.of(Reason.ABSENT, values, member=menu_key))
            case other:
                return Error(Fault.of(Reason.INVALID, menu_key, other))

    def read(case: Basis) -> Outcome[Basis]:
        def rebuilt(texture: msgspec.Struct, cut: textures.MapRange) -> Outcome[Basis]:
            return decoded(msgspec.structs.replace(case, texture=texture, cut=cut), values, item_key(prefix, type(case)))

        return joined(rebuilt, decoded(case.texture, values, item_key(prefix, type(case), type(case).texture)), decoded(case.cut, values, item_key(prefix, type(case), type(case).cut)))

    return pick_kind().map(lambda kind: current if isinstance(current, kind) else kind()).bind(read)


def noise_origin(seed: Scalar, stream: Scalar) -> Expr:
    """Decorrelated 3D texture origin hashed from `(seed, stream)` over 256 units per axis."""
    hashed_color = Expr(
        kind=bpy.types.ShaderNodeTexWhiteNoise, inputs=(("Vector", xyz(seed, stream, 0.0)), ("W", 0.0)), members={"noise_dimensions": "4D"}, socket="Color", socket_type=bpy.types.NodeSocketColor
    )
    return vector("SCALE", hashed_color, 256.0)


def textured(
    shell: InputReader, panel: InterfacePanel, selected_basis: Basis, point: Expr, time: Scalar, seed: Scalar, *, loss: Scalar = 0.0, streams: tuple[int, *tuple[int, ...]]
) -> tuple[tuple[Expr, Expr], ...]:
    """Returns `(density, tone)` per stream of the basis panel's texture menu, every stream switched by one Menu Switch."""

    def streamed(case: Basis) -> tuple[Expr, ...]:
        read = Some(lambda *path: shell.input(panel.socket(type(case), *path)))
        return tuple(part for stream in streams for part in drawn(case, point, time, noise_origin(seed, float(stream)), read, loss))

    columns: tuple[Expr, ...] = menus(shell.input(panel, TEXTURE_SOCKET), {MenuItem.of(type(case)): streamed(case) for case in cased(BASIS_KINDS, selected_basis)})
    return tuple(zip(columns[::2], columns[1::2]))


def drawn(case: Basis, point: Expr, time: Scalar, offset: Expr, read: Option[Callable[[*tuple[object, ...]], Expr]], loss: Scalar = 0.0) -> tuple[Expr, Expr]:
    """Density and tone of one procedural texture basis case at a decorrelation offset."""

    def operand(held: Scalar, *path: object) -> Scalar:
        return read.map(lambda reader: reader(*path)).default_value(held)

    def linked(field: object) -> Callable[[MemberDescriptorType, Value], Term]:
        return lambda member, default: read.map(lambda reader: reader(field, member)).default_value(default)

    def sampled() -> Expr:
        match case:
            case Perlin(texture=noise, stretch=stretch):
                return textures.evolving(noise, (point + offset) / xyz(1.0, operand(stretch, Perlin.stretch), 1.0), time, linked=linked(Perlin.texture))
            case Voronoi(texture=texture) | Gabor(texture=texture) | Magic(texture=texture):
                return textures.evolving(texture, point + offset, time, linked=linked(type(case).texture))
            case Wave(texture=wave):
                phase: object = textures.Wave.phase_offset
                travel = math("MULTIPLY_ADD", time, -tau, operand(wave.phase_offset, Wave.texture, phase))
                lookup = linked(Wave.texture)
                return wave.node(point + vector("MULTIPLY", offset, (0.0, 0.0, 1.0)), linked=lambda field, default: travel if field == phase else lookup(field, default))
            case White(texture=noise, spacing=spacing):
                cell_size = operand(spacing, White.spacing)
                return textures.evolving(noise, vector("FLOOR", (point + offset) / xyz(cell_size, cell_size, 1.0)), math("FLOOR", time), linked=linked(White.texture))

    density = case.cut.node(sampled() - loss, linked=linked(type(case).cut))
    match case:
        case Voronoi(cell_color=cell_color):
            color = textures.evolving(case.feature_cells, point + offset, time, socket="Color", socket_type=bpy.types.NodeSocketColor, linked=linked(Voronoi.texture))
            gate = operand(cell_color, Voronoi.cell_color)
            return switched(gate, density, density * color["Green"]), switched(gate, density, color["Red"])
        case _:
            return density, density


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "BLEND",
    "BORDERS",
    "CHANNELS",
    "FORMULAS",
    "HIGHLIGHTS",
    "KEY",
    "KEYS",
    "LUMINANCE",
    "MASK",
    "MODE",
    "MODES",
    "OPACITY",
    "OPERATIONS",
    "OUTLINES",
    "PIN_ROWS",
    "PROFILE",
    "QUALIFIER",
    "SHAPE",
    "TRACK_MATTE",
    "TRANSITION",
    "Basis",
    "Blend",
    "Border",
    "Bounded",
    "FrameSpace",
    "Gabor",
    "InputReader",
    "Join",
    "Magic",
    "MaskOperation",
    "PathStep",
    "Perlin",
    "PixelGrid",
    "Voronoi",
    "Wave",
    "White",
    "angular",
    "band",
    "based",
    "bases",
    "blended",
    "box",
    "cased",
    "coverage",
    "cross",
    "diamond",
    "dimensions",
    "drawn",
    "edge",
    "ellipse",
    "extended",
    "folded",
    "grid",
    "heart",
    "highlight",
    "lattice",
    "line",
    "linear",
    "luminance",
    "luminance_group",
    "mask",
    "mask_coverage",
    "masked",
    "matte",
    "mixback",
    "mixed_back",
    "outlined",
    "photoshop",
    "pin_rows",
    "pinned",
    "polygon",
    "profiled",
    "qualifier",
    "radial",
    "rectangular",
    "relayed",
    "rotated",
    "shape",
    "shorter",
    "stroke",
    "textured",
    "triangle",
    "turned",
    "uv_mapped",
    "wipe",
]
