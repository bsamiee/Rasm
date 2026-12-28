"""Places in the picture: frames, pixel grids, borders, pinned rows and folds, and reading a picture through a field of offsets."""

from enum import IntEnum
from typing import Annotated, Final, Literal, Self

import bpy
from expression import Option
import msgspec
import numpy
import OpenImageIO

from rasm.compositing.color.transforms import AXES
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.conditions import menu_switch, switch, where
from rasm.nodes.expressions.values import (
    combine_matrix,
    combine_transform,
    combine_xyz,
    Expr,
    Input,
    invert_matrix,
    math,
    project_point,
    separate_matrix,
    set_alpha,
    transform_direction,
    vector_math,
    vector_rotate,
)
from rasm.nodes.interfaces.items import MenuItem
from rasm.nodes.interfaces.sockets import NodeInput, Socket
from rasm.rasters.frames import Homography
from rasm.records.fields import Identifier

# --- [VALUES] ---------------------------------------------------------------------------

PIN_ROWS: Final = tuple(Socket(key=key, kind=bpy.types.NodeSocketVector, description="Corner pin homography row") for key in ("first", "second", "third"))

# --- [TYPES] ----------------------------------------------------------------------------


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


class PixelGrid(msgspec.Struct, frozen=True, kw_only=True):
    """Data-window UV centers and steps, displayed pixel centers, single-value window offset, and displayed sides in pixels."""

    base: Expr
    inverse: Expr
    point: Expr
    offset: Expr
    sides: Expr

    @classmethod
    def of(cls, image: Input[float], /) -> Self:
        """Builds the grid over an image's realized data window."""
        realized = Expr(kind=bpy.types.CompositorNodeBlur, inputs=(("Image", image),), socket="Image", socket_type=bpy.types.NodeSocketColor)
        pixel = Expr(kind=bpy.types.CompositorNodeImageCoordinates, inputs=(("Image", realized),), socket="Pixel", socket_type=bpy.types.NodeSocketVector)
        lowest = tuple(Expr(kind=bpy.types.CompositorNodeLevels, inputs=(("Image", pixel), ("Channel", channel)), socket="Minimum") for channel in ("Red", "Green"))
        centre, offset, inverse = vector_math("ADD", pixel, (0.5, 0.5, 0.0)), combine_xyz(*lowest), vector_math("DIVIDE", (1.0, 1.0, 0.0), dimensions(image))
        sides = Expr(
            kind=bpy.types.CompositorNodeRelativeToPixel,
            inputs=(("Image", image), ("Float Value", 1.0)),
            members={"data_type": "FLOAT", "reference_dimension": "PER_DIMENSION"},
            socket="Vector Value",
            socket_type=bpy.types.NodeSocketVector,
        )
        return cls(base=vector_math("MULTIPLY_ADD", vector_math("SUBTRACT", centre, offset), inverse, (0.0, 0.0, 1.0)), inverse=inverse, point=centre, offset=offset, sides=sides)

    def at(self, offset: Input[float] | tuple[float, ...], scale: Input[float] | tuple[float, ...]) -> Expr:
        """Builds Map UV coordinate `offset * scale + base`."""
        return vector_math("MULTIPLY_ADD", offset, scale, self.base)

    def neighbor(self, image: Expr, step: tuple[int, int], /) -> Expr:
        """Reads the pixel a whole number of steps away, the edge pixel standing in for those outside."""
        return uv_mapped(image, self.at((*map(float, step), 0.0), self.inverse), interpolation="Nearest", extension=("Extend", "Extend"), socket_type=image.socket_type)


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
    def of(cls, source: Input[float], aspect: Input[float], scale: Input[float] = 1.0, /) -> Self:
        """Builds positions of the camera frame centered in a source."""
        grid_space = PixelGrid.of(source)
        axes = combine_xyz(aspect, 1.0)
        margin = math("MULTIPLY_ADD", scale, -0.5, 0.5)
        camera, offset = vector_math("SCALE", grid_space.sides, scale), vector_math("SCALE", grid_space.sides, margin)
        sized = vector_math("MULTIPLY", camera, axes)
        greater = math("MAXIMUM", sized["X"], sized["Y"])
        point, extent = vector_math("DIVIDE", vector_math("MULTIPLY", vector_math("SUBTRACT", grid_space.point, offset), axes), greater), vector_math("DIVIDE", sized, greater)
        return cls(
            point=point,
            extent=extent,
            greater=greater,
            fraction=vector_math("DIVIDE", point, extent),
            scale=vector_math("DIVIDE", greater, axes),
            uv_scale=vector_math("MULTIPLY", camera, grid_space.inverse),
            margin=vector_math("MULTIPLY_ADD", vector_math("SUBTRACT", offset, grid_space.offset), grid_space.inverse, (0.0, 0.0, 1.0)),
        )

    def about(self, center: Input = (0.5, 0.5), rotation: Input[float] | None = None) -> Expr:
        """Place of each pixel about a point in frame fractions, over greater frame sides, turned back by a rotation."""
        offset = self.point - vector_math("MULTIPLY", center, self.extent)
        return offset if rotation is None else vector_rotate(offset, rotation, inverted=True)

    def shifted(self, offset: Expr, coverage: Input[float] = 1.0) -> Expr:
        """Frame fractions each pixel is read from once the picture moves by an offset over greater frame sides, with a coverage in Z."""
        place = (self.point - offset) / self.extent
        return combine_xyz(place["X"], place["Y"], coverage)

    def sampled(self, fraction: Input[float]) -> Expr:
        """Maps camera frame fractions from the bottom-left corner to the Map UV coordinate of the source, coverage 1 in Z."""
        return vector_math("MULTIPLY_ADD", fraction, self.uv_scale, self.margin)

    def covered(self, position: Expr) -> Expr:
        """Maps camera frame fractions to the Map UV coordinate keeping their geometric coverage in Z."""
        uv = self.sampled(position)
        return combine_xyz(uv["X"], uv["Y"], position["Z"])

    def from_uv(self, uv: Input[float] | tuple[float, ...]) -> Expr:
        """Maps a Map UV coordinate of the source back to camera frame fractions with unit coverage in Z."""
        return vector_math("ADD", vector_math("DIVIDE", vector_math("SUBTRACT", uv, self.margin), self.uv_scale), (0.0, 0.0, 1.0))

    def pixels(self, length: Input[float]) -> Expr:
        """Converts a length over the greater frame side to stored X pixels."""
        return math("MULTIPLY", length, self.scale["X"])

    def pixel_size(self, length: Input[float] | tuple[float, ...]) -> Expr:
        """Converts a length or 2D size over the greater frame side to stored pixels per axis."""
        return vector_math("MULTIPLY", length, self.scale)

    def placement(
        self,
        position: Input[float] | tuple[float, ...],
        rotation: Input[float],
        scale: Input[float] | tuple[float, ...],
        skew: Input[float] | tuple[float, ...],
        pivot: Input[float] | tuple[float, ...],
    ) -> Expr:
        """Builds scale, X and Y shear, and rotation about pivot, then translation."""
        pivot_point = vector_math("MULTIPLY", pivot, self.extent)
        scale_x, scale_y, skew_x, skew_y = (
            term[axis] if isinstance(term, Expr) else Expr(kind=bpy.types.ShaderNodeSeparateXYZ, inputs=(("Vector", term),), socket=axis) for term in (scale, skew) for axis in AXES[:2]
        )
        horizontal, vertical = combine_matrix({(1, 2): math("TANGENT", skew_x)}), combine_matrix({(2, 1): math("TANGENT", skew_y)})
        turn = combine_transform(rotation=Expr(kind=bpy.types.FunctionNodeEulerToRotation, inputs=(("Euler", combine_xyz(z=rotation)),), socket="Rotation"))
        linear_part = turn @ (vertical @ (horizontal @ combine_transform(scale=combine_xyz(scale_x, scale_y, 1.0))))
        shift = vector_math("SUBTRACT", vector_math("MULTIPLY_ADD", position, self.extent, pivot_point), transform_direction(pivot_point, linear_part))
        return combine_transform(translation=shift) @ linear_part

    def placed(self, source: Input[float], forward: Expr) -> Expr:
        """Places the displayed rectangle through rotate, scale, rotate, and translate nodes of the matrix's SVD."""
        basis = combine_transform(scale=combine_xyz(self.scale["X"], self.scale["Y"], 1.0))
        pixel = basis @ (forward @ invert_matrix(basis))
        planar = combine_matrix({**{(row, column): separate_matrix(pixel, row, column) for column in range(1, 3) for row in range(1, 3)}, (3, 3): 0.0})
        decomposed = Expr.of(bpy.types.FunctionNodeMatrixSVD, planar, socket="S", socket_type=bpy.types.NodeSocketVector)
        reflection = math("SIGN", Expr.of(bpy.types.FunctionNodeMatrixDeterminant, pixel))
        center = vector_math("SCALE", self.extent, 0.5)
        location = dimensions(source).at("Location", bpy.types.NodeSocketVector)

        def rotated_image(image: Expr, side: Literal["U", "V"], direction: float) -> Expr:
            factor = decomposed.at(side, bpy.types.NodeSocketMatrix)
            angle = math("ARCTAN2", separate_matrix(factor, 2, 1), separate_matrix(factor, 1, 1)) * direction
            return Expr(kind=bpy.types.CompositorNodeRotate, inputs=(("Image", image), ("Angle", angle)), socket="Image", socket_type=bpy.types.NodeSocketColor)

        def translated(image: Input[float], offset: Expr) -> Expr:
            return Expr(kind=bpy.types.CompositorNodeTranslate, inputs=(("Image", image), ("X", offset["X"]), ("Y", offset["Y"])), socket="Image", socket_type=bpy.types.NodeSocketColor)

        unrotated = rotated_image(translated(source, vector_math("SCALE", location, -1.0)), "V", -1.0)
        stretched = Expr(
            kind=bpy.types.CompositorNodeScale, inputs=(("Image", unrotated), ("X", decomposed["X"]), ("Y", decomposed["Y"] * reflection)), socket="Image", socket_type=bpy.types.NodeSocketColor
        )
        shifted = vector_math("MULTIPLY_ADD", vector_math("SUBTRACT", forward @ center, center), self.scale, location)
        image = translated(rotated_image(stretched, "U", 1.0), shifted)
        return switch(invert_matrix(pixel).at("Invertible", bpy.types.NodeSocketBool), (0.0, 0.0, 0.0, 0.0), image)


class Placement(msgspec.Struct, frozen=True, kw_only=True):
    """Where a picture lies in the frame: scaled, sheared and turned about a pivot, then moved."""

    position: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Shift in frame fractions")] = (0.0, 0.0)
    rotation: Annotated[Input[float], msgspec.Meta(description="Counterclockwise turn about the pivot", extra={"unit": "rad", "usual": (-0.175, 0.175)})] = 0.0
    scale: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Size sideways and upward, below zero mirroring the picture")] = (1.0, 1.0)
    skew: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Slant sideways and upward", extra={"unit": "rad"})] = (0.0, 0.0)
    pivot: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Point that stays in place, in frame fractions")] = (0.5, 0.5)

    def matrix(self, space: FrameSpace, /) -> Expr:
        """Transform of positions over the greater frame side, inside a graph."""
        return space.placement(self.position, self.rotation, self.scale, self.skew, self.pivot)

    def placed(self, image: Expr, space: FrameSpace, /) -> Expr:
        """Image laid in the frame, transparent past its edges, inside a graph."""
        return space.placed(image, self.matrix(space))


class WarpSampling(msgspec.Struct, frozen=True, kw_only=True):
    """What lies past the edges of the picture, and how it is read between pixels."""

    extension_x: Annotated[Input[Border], msgspec.Meta(description="What lies past the left and right edges")] = Border.CLAMP
    extension_y: Annotated[Input[Border], msgspec.Meta(description="What lies past the top and bottom edges")] = Border.CLAMP
    interpolation: Annotated[Input[str], NodeInput(node=bpy.types.CompositorNodeMapUV, input="Interpolation")] = "Anisotropic"

    def read(self, image: Expr, place: Expr, frame: FrameSpace, /) -> Expr:
        """Reads an image at frame fractions, clear where their coverage in Z is 0."""
        return extended(image, frame.covered(place), (self.extension_x, self.extension_y), clipped=True, interpolation=self.interpolation)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [EXTENTS]


def dimensions(image: Input[float]) -> Expr:
    """Data-window size of an image in pixels."""
    return Expr(kind=bpy.types.CompositorNodeImageInfo, inputs=(("Image", image),), socket="Dimensions", socket_type=bpy.types.NodeSocketVector)


def shorter(extent: Expr) -> Expr:
    """Builds smaller side of 2D extent."""
    return math("MINIMUM", extent["X"], extent["Y"])


# --- [PROJECTION]


def pin_rows(homography: Option[Homography]) -> dict[Identifier, Value]:
    """Returns the `PIN_ROWS` values of the homography taking the unit plane onto an image quad, the identity rows without one."""
    rows = homography.map(lambda found: found.matrix).default_with(lambda: numpy.eye(3)).tolist()
    return {socket.key: tuple(row) for socket, row in zip(PIN_ROWS, rows, strict=True)}


def pinned(fraction: Expr, rows: tuple[Expr, Expr, Expr], *, forward: bool) -> Expr:
    """Maps camera frame fractions through a corner pin homography, coverage in Z kept where the position faces the plane."""
    homography = combine_matrix({(row, column): held[axis] for row, held in zip((1, 2, 4), rows) for column, axis in zip((1, 2, 4), AXES)})
    mapping = homography if forward else invert_matrix(homography)
    planar = vector_math("MULTIPLY", fraction, (1.0, 1.0, 0.0))
    last_row = combine_xyz(*(separate_matrix(mapping, 4, column) for column in (1, 2, 4)))
    front = vector_math("DOT_PRODUCT", last_row, vector_math("ADD", planar, (0.0, 0.0, 1.0))) > 0.0
    position = where(front, project_point(planar, mapping), (0.0, 0.0, 0.0))
    return vector_math("MULTIPLY_ADD", (0.0, 0.0, 1.0), fraction["Z"] * front, position)


# --- [SAMPLING]


def uv_mapped(
    image: Input, uv: Input, *, interpolation: Input = "Bilinear", extension: tuple[Input, Input] = ("Clip", "Clip"), socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketColor
) -> Expr:
    """Samples an image at Map UV positions under one interpolation and each axis' extension."""
    inputs = (("Image", image), ("UV", uv), ("Interpolation", interpolation), ("Extension X", extension[0]), ("Extension Y", extension[1]))
    return Expr(kind=bpy.types.CompositorNodeMapUV, inputs=inputs, socket="Image", socket_type=socket_type)


def folded(border: Border | Input[float], coordinate: Expr, /) -> tuple[Expr, Expr | float]:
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
            fold = menu_switch(selector, {MenuItem.of(member): held for member, held in folds.items()})
            return fold, switch(fold.at(MenuItem.of(Border.BLACK).name), 1.0, inside)


def extended(source: Input[float], uv: Expr, borders: Border | Input[float] | tuple[Border | Input[float], Border | Input[float]], *, clipped: bool, interpolation: Input = "Bilinear") -> Expr:
    """Samples source at Map UV positions past its edges under `Border`s."""
    sides = dimensions(source)
    native = {Border.BLACK: "Extend" if clipped else "Clip", Border.CLAMP: "Extend", Border.PERIODIC: "Repeat", Border.MIRROR: "Extend"}

    def native_border(border: Border | Input[float]) -> Border | Expr:
        match border:
            case Border():
                return border
            case selector:
                return menu_switch(selector, {MenuItem.of(member): native[member] for member in Border}, socket_type=bpy.types.NodeSocketMenu)

    def axis(name: Literal["X", "Y"], choice: Border | Expr) -> tuple[Expr, Expr | float, Input]:
        coordinate = uv[name]
        mirrored = math("PINGPONG", coordinate, 1.0)
        edge_fade = math("MULTIPLY_ADD", math("MINIMUM", coordinate, 1.0 - coordinate), sides[name], 0.5, clamp=True)
        match choice:
            case Border() as border:
                return (mirrored if border is Border.MIRROR else coordinate), (edge_fade if border is Border.BLACK else 1.0), native[border]
            case mode:
                return switch(mode.at(MenuItem.of(Border.MIRROR).name), coordinate, mirrored), switch(mode.at(MenuItem.of(Border.BLACK).name), 1.0, edge_fade), mode

    match borders:
        case Border() | Expr() | float() | int() as border:
            horizontal = vertical = native_border(border)
        case across, up:
            horizontal, vertical = native_border(across), native_border(up)
    (x, x_coverage, x_extension), (y, y_coverage, y_extension) = axis("X", horizontal), axis("Y", vertical)
    image, cov = uv_mapped(source, combine_xyz(x, y, uv["Z"]), interpolation=interpolation, extension=(x_extension, y_extension)), x_coverage * y_coverage
    return set_alpha(image, cov, mask=True) if clipped and isinstance(cov, Expr) else image


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Border", "FrameSpace", "PixelGrid", "Placement", "WarpSampling", "dimensions", "extended", "folded", "pinned", "shorter", "uv_mapped"]
