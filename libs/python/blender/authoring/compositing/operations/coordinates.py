"""Image coordinates, camera frames, projective mapping, and border sampling."""

from enum import IntEnum
from typing import Final, Literal, Self

import bpy
from expression import Option, Some
import msgspec
import numpy
import OpenImageIO

from rasm.compositing.color.transforms import AXES, with_alpha
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.choices import menu, switched, where
from rasm.nodes.expressions.terms import Expr, math, Scalar, Term, vector, xyz
from rasm.nodes.geometry.matrices import cell, composed, inverted, matrix, transform, transformed
from rasm.nodes.graphs.topology import End
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.ports import Socket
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


BORDERS: Final = MenuItems.of(Border)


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
        turn = transform(rotation=Expr(kind=bpy.types.FunctionNodeEulerToRotation, inputs=(("Euler", xyz(z=rotation)),), socket="Rotation"))
        linear_part = composed(turn, composed(vertical, composed(horizontal, transform(scale=xyz(scale_x, scale_y, 1.0)))))
        shift = vector("SUBTRACT", vector("MULTIPLY_ADD", position, self.extent, pivot_point), transformed(pivot_point, linear_part, kind=bpy.types.FunctionNodeTransformDirection))
        return composed(transform(translation=shift), linear_part)

    def placed(self, source: Scalar, forward: Expr) -> Expr:
        """Places the displayed rectangle through rotate, scale, rotate, and translate nodes of the matrix's SVD."""
        basis = transform(scale=xyz(self.scale["X"], self.scale["Y"], 1.0))
        pixel = composed(basis, composed(forward, inverted(basis)))
        planar = matrix({**{(row, column): cell(pixel, row, column) for column in range(1, 3) for row in range(1, 3)}, (3, 3): 0.0})
        decomposed = Expr.of(bpy.types.FunctionNodeMatrixSVD, planar, socket="S", socket_type=bpy.types.NodeSocketVector)
        reflection = math("SIGN", Expr.of(bpy.types.FunctionNodeMatrixDeterminant, pixel))
        center = vector("SCALE", self.extent, 0.5)
        location = dimensions(source).at("Location", bpy.types.NodeSocketVector)

        def rotated_image(image: Expr, side: Literal["U", "V"], direction: float) -> Expr:
            factor = decomposed.at(side, bpy.types.NodeSocketMatrix)
            angle = math("ARCTAN2", cell(factor, 2, 1), cell(factor, 1, 1)) * direction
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


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [EXTENTS]


def dimensions(image: Scalar) -> Expr:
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
    homography = matrix({(row, column): held[axis] for row, held in zip((1, 2, 4), rows) for column, axis in zip((1, 2, 4), AXES)})
    mapping = homography if forward else inverted(homography)
    planar = vector("MULTIPLY", fraction, (1.0, 1.0, 0.0))
    last_row = xyz(*(cell(mapping, 4, column) for column in (1, 2, 4)))
    front = vector("DOT_PRODUCT", last_row, vector("ADD", planar, (0.0, 0.0, 1.0))) > 0.0
    position = where(front, transformed(planar, mapping, kind=bpy.types.FunctionNodeProjectPoint), (0.0, 0.0, 0.0))
    return vector("MULTIPLY_ADD", (0.0, 0.0, 1.0), fraction["Z"] * front, position)


# --- [SAMPLING]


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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BORDERS", "PIN_ROWS", "Border", "FrameSpace", "PixelGrid", "dimensions", "extended", "folded", "pin_rows", "pinned", "shorter", "uv_mapped"]
