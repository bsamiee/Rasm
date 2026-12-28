"""Shapes, gradients, lightning and letterbox bars drawn over the frame, filled, outlined and glowing."""

from enum import auto, Enum
from functools import cache, reduce
from math import sqrt, tau
from typing import Annotated, Final, override

import bpy
from expression import Ok, Some
import msgspec

from rasm.compositing.color.curves import ramp
from rasm.compositing.color.working_space import SceneColor, Unmanaged
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Mix
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.operations.coordinates import Border, folded, FrameSpace, shorter
from rasm.compositing.operations.emission import OptionalEmission, SpectrumKind, Tint
from rasm.compositing.operations.motion import Oscillation, random_values, RandomPattern
from rasm.compositing.operations.procedural import Perlin, TextureBasis
from rasm.compositing.operations.shapes import (
    angular,
    Bounded,
    box,
    coverage,
    cross,
    diamond,
    ellipse,
    grid,
    heart,
    Join,
    lattice,
    line,
    linear,
    polygon,
    radial,
    rectangular,
    stroke,
    triangle,
    turned,
)
from rasm.datablocks.rna.enums import DescribedEnum
from rasm.nodes.expressions.conditions import menu_switch, switch
from rasm.nodes.expressions.textures import MapRange, Noise
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, mix, set_alpha, vector_math, vector_rotate
from rasm.nodes.groups.functions import GroupFunction, node_group
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.sockets import Fixed, PanelToggle
from rasm.nodes.settings.curves import ColorRamp
from rasm.rasters.sampling.noise import Seed, stream
from rasm.records.faults import Outcome
from rasm.records.fields import NonNegative, Unit
from rasm.render.view_layers.passes import PassRequest

# --- [TYPES] ----------------------------------------------------------------------------

type Invert = Annotated[Input[bool], msgspec.Meta(description="Paint everything outside the area")]
type Point = Annotated[Expr, bpy.types.NodeSocketVector]

# --- [FIGURES]


class FigurePrimitive(DescribedEnum):
    """Form of a figure."""

    BOX = auto(), "Rectangle with rounded corners"
    ELLIPSE = auto(), "Ellipse, or a diamond at a low exponent and nearly a box at a high one"
    TRIANGLE = auto(), "Triangle of three corners set apart"
    CROSS = auto(), "Plus sign, or an X when turned"
    HEART = auto(), "Heart"
    LINE = auto(), "Round-ended line drawn between two shares of its length"
    BAR = auto(), "Box filled to a share, as a progress bar is"
    GRID = auto(), "Lines of a grid, or of bricks when every second row shifts"
    POLYGON = auto(), "Regular polygon, or a star when its sides are pulled in"
    RING = auto(), "Band along the inside of an ellipse"


class BarGrowth(Enum):
    """Side a bar fills from."""

    START = auto()
    CENTER = auto()
    EDGES = auto()


class Sides(msgspec.Struct, frozen=True, kw_only=True):
    """Width and height."""

    width: Annotated[Input[NonNegative], msgspec.Meta(description="Full width over greater frame side")] = 0.4
    height: Annotated[Input[NonNegative], msgspec.Meta(description="Full height over greater frame side")] = 0.2


class Box(Sides, frozen=True, kw_only=True):
    """Rectangle with rounded corners."""

    roundness: Annotated[Input[Unit], msgspec.Meta(description="Corner radius over the shorter half side")] = 0.0

    def field(self, point: Expr) -> Bounded:
        """Signed distance to the outline."""
        return box(point, self.width, self.height, self.roundness)


class Ellipse(Sides, frozen=True, kw_only=True):
    """Ellipse inside a width and height."""

    exponent: Annotated[Input[float], msgspec.Meta(ge=1.0, description="A diamond at 1, an ellipse at 2, nearing a box above", extra={"usual": (1.0, 8.0)})] = 2.0

    def field(self, point: Expr) -> Bounded:
        """Signed distance to the outline."""
        return ellipse(point, self.width, self.height, self.exponent)


class Triangle(msgspec.Struct, frozen=True, kw_only=True):
    """Triangle of three corners."""

    vertex_a: Annotated[Input[tuple[float, float]], msgspec.Meta(description="First corner from the figure's position, over greater frame side")] = (0.0, 0.1)
    vertex_b: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Second corner from the figure's position, over greater frame side")] = (-0.05 * sqrt(3.0), -0.05)
    vertex_c: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Third corner from the figure's position, over greater frame side")] = (0.05 * sqrt(3.0), -0.05)
    roundness: Annotated[Input[Unit], msgspec.Meta(description="Corner rounding over the radius of the circle inside")] = 0.0

    def field(self, point: Expr) -> Bounded:
        """Signed distance to the outline."""
        return triangle(point, self.vertex_a, self.vertex_b, self.vertex_c, self.roundness)


class Cross(msgspec.Struct, frozen=True, kw_only=True):
    """Two bars crossing in the middle."""

    length: Annotated[Input[NonNegative], msgspec.Meta(description="Length of the upright bar over greater frame side")] = 0.2
    thickness: Annotated[Input[Unit], msgspec.Meta(description="Width of the bars over that length")] = 0.3
    aspect: Annotated[Input[NonNegative], msgspec.Meta(description="Length of the level bar over the upright one")] = 1.0
    roundness: Annotated[Input[Unit], msgspec.Meta(description="Corner radius over half a bar's width")] = 0.0

    def field(self, point: Expr) -> Bounded:
        """Signed distance to the outline."""
        return cross(point, self.length, self.thickness, self.aspect, self.roundness)


class Heart(msgspec.Struct, frozen=True, kw_only=True):
    """Heart standing on its tip."""

    height: Annotated[Input[NonNegative], msgspec.Meta(description="Height over greater frame side")] = 0.2

    def field(self, point: Expr) -> Bounded:
        """Signed distance to the outline."""
        return heart(point, self.height)


class Line(msgspec.Struct, frozen=True, kw_only=True):
    """Line that can be drawn on and off."""

    length: Annotated[Input[NonNegative], msgspec.Meta(description="Full length over greater frame side")] = 0.4
    thickness: Annotated[Input[NonNegative], msgspec.Meta(description="Line width over greater frame side")] = 0.005
    start: Annotated[Input[Unit], msgspec.Meta(description="Where the line starts along its length")] = 0.0
    end: Annotated[Input[Unit], msgspec.Meta(description="Where the line ends along its length")] = 1.0

    def field(self, point: Expr) -> Bounded:
        """Signed distance to the outline."""
        return line(point, self.length, self.thickness, self.start, self.end)


class Bar(Box, frozen=True, kw_only=True):
    """Rounded box filled to a share."""

    completion: Annotated[Input[Unit], msgspec.Meta(description="Share of the bar that is filled")] = 0.5
    growth: Annotated[Input[BarGrowth], msgspec.Meta(description="Side the bar fills from")] = BarGrowth.START

    @override
    def field(self, point: Expr) -> Bounded:
        """Signed distance to the outline of the filled part."""
        filled, half = math("MULTIPLY", self.width, self.completion), math("MULTIPLY", self.width, 0.5)
        clip = menu_switch(self.growth, {BarGrowth.START: point["X"] - filled + half, BarGrowth.CENTER: abs(point["X"]) - filled * 0.5, BarGrowth.EDGES: half - filled * 0.5 - abs(point["X"])})
        shown = switch(clip.at(MenuItem.of(BarGrowth.EDGES).name), filled, filled * 0.5)
        return Bounded(distance=math("MAXIMUM", box(point, self.width, self.height, self.roundness).distance, clip), width=math("MINIMUM", shown, self.height))


class Grid(msgspec.Struct, frozen=True, kw_only=True):
    """Grid of cells, whose rows can shift like bricks."""

    cell_width: Annotated[Input[NonNegative], msgspec.Meta(description="Width of a cell over greater frame side")] = 0.1
    cell_height: Annotated[Input[NonNegative], msgspec.Meta(description="Height of a cell over greater frame side")] = 0.1
    line: Annotated[Input[NonNegative], msgspec.Meta(description="Line width over greater frame side")] = 0.002
    offset: Annotated[Input[Unit], msgspec.Meta(description="Shift of every second row over the cell width")] = 0.0

    def field(self, point: Expr) -> Bounded:
        """Signed distance to the lines."""
        return grid(point, self.cell_width, self.cell_height, self.line, self.offset)


class Polygon(msgspec.Struct, frozen=True, kw_only=True):
    """Regular polygon or star."""

    radius: Annotated[Input[NonNegative], msgspec.Meta(description="Distance from the middle to a corner over greater frame side")] = 0.2
    sides: Annotated[Input[int], msgspec.Meta(ge=3, description="Corners", extra={"usual": (3, 12)})] = 5
    inset: Annotated[Input[Unit], msgspec.Meta(description="How far the middle of each side is pulled in, making a star")] = 0.0
    roundness: Annotated[Input[Unit], msgspec.Meta(description="Corner rounding over the radius")] = 0.0

    def field(self, point: Expr) -> Bounded:
        """Signed distance to the outline."""
        return polygon(point, self.radius, self.sides, self.inset, self.roundness)


class Ring(Ellipse, frozen=True, kw_only=True):
    """Band inside an ellipse."""

    thickness: Annotated[Input[Unit], msgspec.Meta(description="Width of the band over the shorter half side")] = 0.1

    @override
    def field(self, point: Expr) -> Bounded:
        """Signed distance to the band."""
        return ellipse(point, self.width, self.height, self.exponent).ring(self.thickness)


class Figure(msgspec.Struct, frozen=True, kw_only=True):
    """One form placed and turned in the frame."""

    primitive: Annotated[Input[FigurePrimitive], msgspec.Meta(description="Form of the figure")] = FigurePrimitive.ELLIPSE
    position: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Middle in frame fractions")] = (0.5, 0.5)
    rotation: Annotated[Input[float], msgspec.Meta(description="Counterclockwise turn", extra={"unit": "rad"})] = 0.0
    fit_short_side: Annotated[Input[bool], msgspec.Meta(description="Measure lengths over the shorter frame side")] = False
    box: Box = Box()
    ellipse: Ellipse = Ellipse()
    triangle: Triangle = Triangle()
    cross: Cross = Cross()
    heart: Heart = Heart()
    line: Line = Line()
    bar: Bar = Bar(width=0.8, height=0.05)
    grid: Grid = Grid()
    polygon: Polygon = Polygon()
    ring: Ring = Ring()

    def field(self, frame: FrameSpace) -> Bounded:
        """Signed distance to the chosen form over greater frame sides."""
        scale = switch(self.fit_short_side, 1.0, shorter(frame.extent))
        point = turned(frame, self.position, self.rotation) / scale
        forms = (self.box, self.ellipse, self.triangle, self.cross, self.heart, self.line, self.bar, self.grid, self.polygon, self.ring)
        return Bounded.of(menu_switch(self.primitive, {kind: form.field(point).packed for kind, form in zip(FigurePrimitive, forms, strict=True)}) * scale)


# --- [GRADIENTS]


class GradientGeometry(DescribedEnum):
    """Way a gradient runs."""

    LINEAR = auto(), "Across the frame in one direction"
    RADIAL = auto(), "In rings around a point"
    ANGULAR = auto(), "Once around a point, as a clock hand sweeps"
    DIAMOND = auto(), "In squares standing on a corner"
    RECTANGULAR = auto(), "In rectangles around a point"


class Course(msgspec.Struct, frozen=True, kw_only=True):
    """Where a gradient starts and how it is turned."""

    origin: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Point the gradient starts from in frame fractions")] = (0.5, 0.5)
    angle: Annotated[Input[float], msgspec.Meta(description="Counterclockwise turn", extra={"unit": "rad"})] = 0.0

    def local(self, frame: FrameSpace) -> Expr:
        """Place of each pixel from the origin, turned back."""
        return turned(frame, self.origin, self.angle)

    def parameter(self, frame: FrameSpace) -> Expr:
        """Share of the way around the origin."""
        return angular(self.local(frame))


class LinearCourse(Course, frozen=True, kw_only=True):
    """Gradient across the frame."""

    length: Annotated[Input[NonNegative], msgspec.Meta(description="Distance from the first color to the last over greater frame side")] = 1.0
    sweep: Annotated[Input[NonNegative], msgspec.Meta(description="Bend into arrowheads, 45 degrees at 1")] = 0.0

    @override
    def parameter(self, frame: FrameSpace) -> Expr:
        """Share of the way along the length."""
        return linear(self.local(frame), self.length, self.sweep)


class RadialCourse(Course, frozen=True, kw_only=True):
    """Gradient in rings."""

    radius: Annotated[Input[NonNegative], msgspec.Meta(description="Distance to the last color over greater frame side")] = 0.5
    aspect: Annotated[Input[NonNegative], msgspec.Meta(description="Width of the rings over their height")] = 1.0

    @override
    def parameter(self, frame: FrameSpace) -> Expr:
        """Share of the way to the radius."""
        return radial(self.local(frame), self.radius, self.aspect)


class DiamondCourse(Course, frozen=True, kw_only=True):
    """Gradient in squares standing on a corner."""

    radius: Annotated[Input[NonNegative], msgspec.Meta(description="Distance to the last color over greater frame side")] = 0.5

    @override
    def parameter(self, frame: FrameSpace) -> Expr:
        """Share of the way to the radius."""
        return diamond(self.local(frame), self.radius)


class RectangularCourse(Course, frozen=True, kw_only=True):
    """Gradient in rectangles."""

    width: Annotated[Input[NonNegative], msgspec.Meta(description="Distance to the last color sideways, over greater frame side")] = 0.5
    height: Annotated[Input[NonNegative], msgspec.Meta(description="Distance to the last color upward, over greater frame side")] = 0.5

    @override
    def parameter(self, frame: FrameSpace) -> Expr:
        """Share of the way to the outer rectangle."""
        return rectangular(self.local(frame), self.width, self.height)


class Waves(Oscillation, frozen=True, kw_only=True):
    """Colors running back and forth along the gradient, in motion if the clock runs."""

    use: PanelToggle = False

    def along(self, parameter: Expr) -> Expr:
        """The parameter itself, or its height on the wave."""
        (level,) = self.levels(parameter)
        return switch(self.use, parameter, level)


class GradientPaint(msgspec.Struct, frozen=True, kw_only=True):
    """Colors along a gradient."""

    geometry: Annotated[Input[GradientGeometry], msgspec.Meta(description="Way the gradient runs")] = GradientGeometry.LINEAR
    extension: Annotated[Input[Border], msgspec.Meta(description="What lies past the last color")] = Border.CLAMP
    ramp: Annotated[Input[ColorRamp], bpy.types.NodeSocketClosure, msgspec.Meta(description="Colors from first to last")] = ColorRamp()
    linear: LinearCourse = LinearCourse(origin=(0.0, 0.5))
    radial: RadialCourse = RadialCourse()
    angular: Course = Course()
    diamond: DiamondCourse = DiamondCourse()
    rectangular: RectangularCourse = RectangularCourse()
    waves: Waves = Waves()

    def painted(self, frame: FrameSpace) -> tuple[Expr, Expr]:
        """Color of each pixel, and how much of it shows."""
        courses = (self.linear, self.radial, self.angular, self.diamond, self.rectangular)
        parameter = menu_switch(self.geometry, {kind: course.parameter(frame) for kind, course in zip(GradientGeometry, courses, strict=True)})
        place, inside = folded(self.extension, self.waves.along(parameter))
        color = ramp(self.ramp, place)
        return color, color["Alpha"] * inside


# --- [PAINT]


class FillPaint(DescribedEnum):
    """What the fill is painted with."""

    COLOR = auto(), "One color"
    GRADIENT = auto(), "Colors along a line, around a point or in waves"
    CORNERS = auto(), "Four colors, one from each corner of the frame"
    CELLS = auto(), "Two colors in a grid of cells, by turns or at random"


class CornerPaint(msgspec.Struct, frozen=True, kw_only=True):
    """A color for each corner of the frame, blending between them."""

    top_left: Annotated[Input[SceneColor], msgspec.Meta(description="Color of the top left corner")] = (1.0, 1.0, 1.0, 1.0)
    top_right: Annotated[Input[SceneColor], msgspec.Meta(description="Color of the top right corner")] = (0.0, 0.0, 0.0, 1.0)
    bottom_right: Annotated[Input[SceneColor], msgspec.Meta(description="Color of the bottom right corner")] = (1.0, 1.0, 1.0, 1.0)
    bottom_left: Annotated[Input[SceneColor], msgspec.Meta(description="Color of the bottom left corner")] = (0.0, 0.0, 0.0, 1.0)

    def painted(self, frame: FrameSpace) -> Expr:
        """Color of each pixel."""
        across, up = (MapRange(interpolation_type="SMOOTHERSTEP").node(frame.fraction[axis]) for axis in ("X", "Y"))
        return mix(up, mix(across, self.bottom_left, self.bottom_right), mix(across, self.top_left, self.top_right))


class GridColoring(DescribedEnum):
    """Which cells take which color."""

    CHECKER = auto(), "The two colors by turns, as on a chessboard"
    RANDOM = auto(), "A random mix of the two for each cell"


class CellPaint(Grid, frozen=True, kw_only=True):
    """Two colors in a grid of cells."""

    coloring: Annotated[Input[GridColoring], msgspec.Meta(description="Which cells take which color")] = GridColoring.CHECKER
    first: Annotated[Input[SceneColor], msgspec.Meta(description="First color")] = (0.0, 0.0, 0.0, 1.0)
    second: Annotated[Input[SceneColor], msgspec.Meta(description="Second color")] = (1.0, 1.0, 1.0, 1.0)
    line_color: Annotated[Input[SceneColor], msgspec.Meta(description="Color of the lines between cells")] = (1.0, 1.0, 1.0, 1.0)
    seed: Input[Seed] = 0

    def painted(self, frame: FrameSpace) -> Expr:
        """Color of each pixel."""
        distance, cell = lattice(frame.point, self.cell_width, self.cell_height, self.offset, self.line)
        random = random_values(self.seed, float(stream(CellPaint)), cell["X"], cell["Y"])["Red"]
        weight = menu_switch(self.coloring, {GridColoring.CHECKER: (cell["X"] + cell["Y"]) % 2.0, GridColoring.RANDOM: random})
        return mix(coverage(distance, Some(self.line), 0.0, 1.0 / frame.greater), mix(weight, self.first, self.second), self.line_color)


class Fill(msgspec.Struct, frozen=True, kw_only=True):
    """Color over the area."""

    use: PanelToggle = True
    paint: Annotated[Input[FillPaint], msgspec.Meta(description="What the fill is painted with")] = FillPaint.COLOR
    color: Annotated[Input[SceneColor], msgspec.Meta(description="Color of an even fill")] = (1.0, 1.0, 1.0, 1.0)
    gradient: GradientPaint = GradientPaint()
    corners: CornerPaint = CornerPaint()
    cells: CellPaint = CellPaint()

    def painted(self, frame: FrameSpace) -> tuple[Expr, Expr]:
        """Color of each pixel, and how much of it shows."""
        graded, shown = self.gradient.painted(frame)
        color = menu_switch(self.paint, {FillPaint.COLOR: self.color, FillPaint.GRADIENT: graded, FillPaint.CORNERS: self.corners.painted(frame), FillPaint.CELLS: self.cells.painted(frame)})
        return color, switch(self.use, 0.0, switch(color.at(MenuItem.of(FillPaint.GRADIENT).name), 1.0, shown))


class Ink(msgspec.Struct, frozen=True, kw_only=True):
    """Line around the area."""

    use: PanelToggle = False
    width: Annotated[Input[NonNegative], msgspec.Meta(description="Line width over greater frame side")] = 0.01
    offset: Annotated[Input[NonNegative], msgspec.Meta(description="Gap between the area and the line over greater frame side")] = 0.0
    color: Annotated[Input[SceneColor], msgspec.Meta(description="Line color")] = (1.0, 0.0, 0.0, 1.0)


class Edge(msgspec.Struct, frozen=True, kw_only=True):
    """Softness and roughness of the area's edge."""

    softness: Annotated[Input[NonNegative], msgspec.Meta(description="Width of the soft edge over greater frame side", extra={"usual": (0.0, 0.1)})] = 0.0
    roughness: Annotated[Input[NonNegative], msgspec.Meta(description="Depth of the bumps along the edge over greater frame side", extra={"usual": (0.0, 0.05)})] = 0.0
    seed: Input[Seed] = 0
    texture: Annotated[TextureBasis, msgspec.Meta(description="Texture of the bumps")] = TextureBasis(
        perlin=Perlin(texture=Noise(noise_dimensions="4D", noise_type="RIDGED_MULTIFRACTAL", scale=2.5, detail=15.0, roughness=0.9, gain=74.5, distortion=1.9))
    )


# --- [EFFECTS]


class FigureCombination(DescribedEnum):
    """What the second figure does to the first."""

    NONE = auto(), "The first figure alone"
    UNION = auto(), "Both figures"
    DIFFERENCE = auto(), "The first figure with the second cut out"
    INTERSECTION = auto(), "Where the two figures overlap"
    MORPH = auto(), "A form between the two, by the progress"


class Shape(CompositorRecord, frozen=True, kw_only=True):
    """Draws a figure, or two figures joined, cut from each other or morphed."""

    figure: Figure = Figure()
    combination: Annotated[Input[FigureCombination], msgspec.Meta(description="What the second figure does to the first")] = FigureCombination.NONE
    second: Annotated[Figure, msgspec.Meta(description="Figure combined with the first")] = Figure(position=(0.6, 0.5))
    smoothness: Annotated[Input[NonNegative], msgspec.Meta(description="Rounding of the seam where two figures meet, over greater frame side")] = 0.0
    progress: Annotated[Input[Unit], msgspec.Meta(description="Share of the way from the first figure to the second in a morph")] = 0.5
    fill: Fill = Fill()
    outline: Ink = Ink()
    glow: OptionalEmission = OptionalEmission(kind=SpectrumKind.TINT)
    edge: Edge = Edge()
    invert: Invert = False

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Paints the first figure, or what the second makes of it."""
        first, second = self.figure.field(inputs.space), self.second.field(inputs.space)
        joined = {FigureCombination.UNION: Join.UNION, FigureCombination.DIFFERENCE: Join.DIFFERENCE, FigureCombination.INTERSECTION: Join.INTERSECTION}
        cases = {
            FigureCombination.NONE: first.packed,
            **{kind: first.joined(second, self.smoothness, join).packed for kind, join in joined.items()},
            FigureCombination.MORPH: first.morphed(second, self.progress).packed,
        }
        return drawn_area(inputs, Bounded.of(menu_switch(self.combination, cases)), fill=self.fill, outline=self.outline, glow=self.glow, edge=self.edge, invert=self.invert)

    requested = PassRequest(precise=True)


class Letterbox(CompositorRecord, frozen=True, kw_only=True):
    """Bars that crop the picture to another shape, as a wide film shows on a screen."""

    aspect: Annotated[Input[NonNegative], msgspec.Meta(description="Width over height of what stays visible. At 0 the frame keeps its own", extra={"usual": (1.0, 2.76)})] = 2.39
    inset: Annotated[Input[Unit], msgspec.Meta(description="Further crop on every side, over the shorter half side")] = 0.0
    roundness: Annotated[Input[Unit], msgspec.Meta(description="Corner radius over the shorter half side")] = 0.0
    fill: Annotated[Fill, Unmanaged] = Fill(color=(0.0, 0.0, 0.0, 1.0))
    outline: Annotated[Ink, Unmanaged] = Ink()
    glow: Annotated[OptionalEmission, Unmanaged] = OptionalEmission(kind=SpectrumKind.TINT)
    edge: Edge = Edge()
    invert: Annotated[Input[bool], msgspec.Meta(description="Paint the bars. Off, paint the area between them")] = True

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Paints outside the largest area of the aspect the frame holds."""
        frame, extent = inputs.space, inputs.space.extent
        aspect = switch(math("GREATER_THAN", self.aspect, 0.0), extent["X"] / extent["Y"], self.aspect)
        width = math("MINIMUM", extent["Y"] * aspect, extent["X"])
        height = width / aspect
        margin = math("MINIMUM", width, height) * self.inset
        return drawn_area(
            inputs, box(frame.point - extent * 0.5, width - margin, height - margin, self.roundness), fill=self.fill, outline=self.outline, glow=self.glow, edge=self.edge, invert=self.invert
        )

    requested = PassRequest(precise=True)


class Lightning(CompositorRecord, frozen=True, kw_only=True):
    """Forked bolt between two points, striking anew with every pattern."""

    start: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Point the bolt leaves in frame fractions")] = (0.2, 1.0)
    end: Annotated[Input[tuple[float, float]], msgspec.Meta(description="Point it strikes in frame fractions")] = (0.6, 0.4)
    thickness: Annotated[Input[NonNegative], msgspec.Meta(description="Width of the bolt over greater frame side")] = 0.004
    jaggedness: Annotated[Input[NonNegative], msgspec.Meta(description="How far the bolt strays from a straight line")] = 0.5
    fork_length: Annotated[Input[NonNegative], msgspec.Meta(description="Length of a fork over the bolt's own")] = 0.4
    fork_angle: Annotated[Input[float], msgspec.Meta(ge=0.0, le=tau / 6.0, description="Turn of a fork from the bolt", extra={"unit": "rad"})] = 0.5
    fork_thickness: Annotated[Input[Unit], msgspec.Meta(description="Width of a fork where it leaves, over the bolt's own")] = 0.5
    pattern: RandomPattern = RandomPattern()
    detail: Annotated[int, Fixed, msgspec.Meta(ge=1, description="Times each piece of the bolt is split")] = 5
    forks: Annotated[int, Fixed, msgspec.Meta(ge=0, description="Forks leaving the bolt")] = 3
    glow: OptionalEmission = OptionalEmission(use=True, kind=SpectrumKind.TINT, tint=Tint(start=(0.45, 0.6, 1.0, 1.0), end=(0.85, 0.92, 1.0, 1.0)), intensity=4.0)
    fill: Fill = Fill(use=False)
    outline: Ink = Ink()
    edge: Edge = Edge(softness=0.002)
    invert: Invert = False

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Splits the way from start to end again and again, each middle pushed aside, and grows forks from the first of them."""
        frame = inputs.space
        family, span, seed, pattern = stream(Lightning), 2**self.detail, self.pattern.seed, self.pattern.index
        start, end, radius = self.start * frame.extent, self.end * frame.extent, math("MULTIPLY", self.thickness, 0.5)

        def subdivided(first: Expr, last: Expr, radii: Expr, offset: int) -> Bounded:
            return Bounded.of(channel(self.detail)(frame.point, first, last, radii, float(family + offset), pattern, seed, self.jaggedness))

        @cache
        def vertex(index: int) -> Expr:
            low = index & -index
            return start if index == 0 else end if index == span else bisection(vertex(index - low), vertex(index + low), float(family + index), pattern, seed, self.jaggedness)

        def fork(index: int) -> Bounded:
            level = (index + 1).bit_length()
            cell, remainder = divmod((2 * (index + 1 - 2 ** (level - 1)) + 1) * span, 2**level)
            offset = span + index * (span + 2)
            root = mix(remainder / 2**level, vertex(cell), vertex(cell + 1))
            angle = (drawn(float(family + offset), pattern, seed) * 0.5 + 1.0) * self.fork_angle * (-1.0 if index % 2 else 1.0)
            tip = root + vector_math("SCALE", vector_rotate(end - start, angle), (drawn(float(family + offset + 1), pattern, seed) * 0.5 + 1.0) * self.fork_length)
            return subdivided(root, tip, combine_xyz(radius * self.fork_thickness), offset + 2)

        bolt = reduce(Bounded.nearer, map(fork, range(self.forks)), subdivided(start, end, combine_xyz(radius, radius), 0))
        return drawn_area(inputs, bolt, fill=self.fill, outline=self.outline, glow=self.glow, edge=self.edge, invert=self.invert)

    requested = PassRequest(precise=True)


class Gradient(CompositorRecord, frozen=True, kw_only=True):
    """Fills the frame with a gradient, one color, four corner colors or a grid of cells."""

    fill: Fill = Fill(paint=FillPaint.GRADIENT)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Paints the whole frame, the ramp's own alpha letting the picture through."""
        color, shown = self.fill.painted(inputs.space)
        return Ok(set_alpha(vector_math("SCALE", color, shown), shown))

    requested = PassRequest(precise=True)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PAINTING]


def drawn_area(inputs: GraphInputs, area: Bounded, /, *, fill: Fill, outline: Ink, glow: OptionalEmission, edge: Edge, invert: Input[bool]) -> Outcome[Expr]:
    """Paints an area over nothing, its coverage as alpha and its glow as light added to what lies beneath."""
    frame, pixel = inputs.space, 1.0 / inputs.space.greater
    bumps, _ = edge.texture.sampled(frame.point, 0.0, edge.seed, stream=stream(Edge))
    rough = area.distance - (bumps * 2.0 - 1.0) * edge.roughness
    signed, width = switch(invert, rough, -rough), Some(switch(invert, area.width, math("ADD", edge.softness, pixel)))
    covered, inner, outer = (coverage(signed, width, edge.softness, pixel, growth) for growth in (0.0, outline.offset, math("ADD", outline.offset, outline.width)))

    color, shown = fill.painted(frame)
    filled, outlined = covered * shown, switch(outline.use, 0.0, outer - inner)

    def lit(light: Expr) -> Expr:
        painted = vector_math("SCALE", color, filled) + vector_math("SCALE", outline.color, outlined)
        return set_alpha(painted + switch(glow.use, (0.0, 0.0, 0.0), vector_math("SCALE", light, covered)), filled + outlined)

    return glow.emitter(inputs.config).map(lambda emit: lit(emit(covered)))


# --- [LIGHTNING]


def drawn(family: Input[float], pattern: Input[float], seed: Input[float]) -> Expr:
    """Uniform draw from -1 to 1 for a family, a pattern and a seed."""
    return math("MULTIPLY_ADD", random_values(seed, family, pattern)["Red"], 2.0, -1.0)


@node_group(bpy.types.CompositorNodeTree)
def bisection(start: Point, end: Point, family: Input[float], pattern: Input[float], seed: Input[float], displacement: Input[float]) -> Expr:
    """Middle of a piece of the bolt, pushed sideways by a draw."""
    return mix(0.5, start, end) + vector_rotate(end - start, tau / 4.0) * (drawn(family, pattern, seed) * displacement)


@cache
def channel(depth: int) -> GroupFunction[[Point, Point, Point, Point, Input[float], Input[float], Input[float], Input[float]]]:
    """Group drawing a bolt split a number of times, its end radii in X and Y of `radii`."""

    def body(point: Point, start: Point, end: Point, radii: Point, family: Input[float], pattern: Input[float], seed: Input[float], displacement: Input[float]) -> Expr:
        if depth == 0:
            return stroke(point, start, end, radii["X"], radii["Y"]).packed
        half, lower = float(2 ** (depth - 1)), channel(depth - 1)
        split = bisection(start, end, math("ADD", family, half), pattern, seed, displacement)
        middle = mix(0.5, radii["X"], radii["Y"])
        left = Bounded.of(lower(point, start, split, combine_xyz(radii["X"], middle), family, pattern, seed, displacement))
        return left.nearer(Bounded.of(lower(point, split, end, combine_xyz(middle, radii["Y"]), math("ADD", family, half), pattern, seed, displacement))).packed

    return node_group(bpy.types.CompositorNodeTree, key=f"lightning_channel_{depth}")(body)


# --- [COMPOSITION] ----------------------------------------------------------------------

shape: Final = CompositorEffect(
    Shape,
    category="Creative",
    mix=Mix.RESULT,
    main=(Shape.figure, Figure.ellipse, Ellipse.width),
    synonyms=("shapes", "rectangle", "box", "circle", "ellipse", "polygon", "star", "heart", "cross", "line", "progress bar", "grid", "ring", "sdf", "morph", "boolean", "mask"),
)
gradient: Final = CompositorEffect(
    Gradient,
    category="Creative",
    mix=Mix.RESULT,
    main=(Gradient.fill, Fill.gradient, GradientPaint.linear, LinearCourse.length),
    synonyms=("ramp", "graduated filter", "nd grad", "four color gradient", "checkerboard", "checker", "solid", "fill", "background", "color wash"),
)
lightning: Final = CompositorEffect(Lightning, category="Creative", mix=Mix.RESULT, main=(Lightning.thickness,), synonyms=("bolt", "electricity", "spark", "arc", "thunder", "storm"))
letterbox: Final = CompositorEffect(
    Letterbox,
    category="Creative",
    mix=Mix.RESULT,
    main=(Letterbox.aspect,),
    synonyms=("bars", "crop", "aspect ratio", "widescreen", "cinemascope", "scope", "pillarbox", "matte box", "window", "frame", "border"),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "BarGrowth",
    "FigureCombination",
    "FigurePrimitive",
    "FillPaint",
    "Gradient",
    "GradientGeometry",
    "GridColoring",
    "Letterbox",
    "Lightning",
    "Shape",
    "gradient",
    "letterbox",
    "lightning",
    "shape",
]
