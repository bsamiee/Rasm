"""Distance-field regions painted over the frame in solid, gradient, corner, or cell colors, with their outline and light: placed figures, two figures joined or morphed, an aspect-fitted window, and a lightning bolt of recursive midpoint displacement."""

from collections.abc import Callable
from enum import auto, Enum
from functools import cache, partial, reduce
from math import sqrt, tau
from typing import Annotated, Final, override

import bpy
from expression import NOTHING, Some
import msgspec

from rasm.blender.nodes.content import Ramp
from rasm.blender.nodes.groups import Group, grouped
from rasm.blender.nodes.interface import Interface, InterfacePanel, item_key, Socket
from rasm.blender.nodes.items import MenuItem, MenuItems
from rasm.blender.nodes.terms import Expr, math, mixed, Scalar, switched, Term, vector, xyz
from rasm.blender.nodes.textures import MapRange, Noise
from rasm.blender.render.compositor.color_ops import with_alpha
from rasm.blender.render.compositor.coordinates import Border, BORDERS, folded, FrameSpace, shorter
from rasm.blender.render.compositor.effects import CompositorEffect, CompositorRecord, EffectScale, Mix, precise
from rasm.blender.render.compositor.emission import Emission, emission, emitted, Tint
from rasm.blender.render.compositor.inputs import GraphInputs, path_key, Step
from rasm.blender.render.compositor.motion import CLOCK, Clock, clocked, hashed, SEED, timing
from rasm.blender.render.compositor.procedural import bases, Basis, Perlin, textured
from rasm.blender.render.compositor.shapes import (
    angular,
    Bounded,
    box,
    coverage,
    cross,
    diamond,
    ellipse,
    heart,
    Join,
    lattice,
    line,
    linear,
    polygon,
    PROFILE,
    profiled,
    radial,
    rectangular,
    rotated,
    stroke,
    triangle,
    turned,
)
from rasm.imaging.sampling.tiles import stream
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------

type Point = Annotated[Expr, bpy.types.NodeSocketVector]


class Growth(Enum):
    """Point a bar fills from toward its completion share."""

    START = auto()
    CENTER = auto()
    EDGES = auto()


class CellPattern(Enum):
    """Alternating or seeded colors of lattice cells."""

    CHECKER = auto()
    RANDOM = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------

# --- [SIZES]

WIDTH: Final = Socket(key="width", kind=bpy.types.NodeSocketFloat, description="Full width over greater frame side", min_value=0.0, default_value=0.4)
HEIGHT: Final = Socket(key="height", kind=bpy.types.NodeSocketFloat, description="Full height over greater frame side", min_value=0.0, default_value=0.2)
ROUNDNESS: Final = Socket(key="roundness", kind=bpy.types.NodeSocketFloatFactor, description="Corner radius over shorter half side")
EXPONENT: Final = Socket(key="exponent", kind=bpy.types.NodeSocketFloat, description="Superellipse power, 1 giving diamond and 2 ellipse", min_value=1.0, default_value=2.0)

# --- [PRIMITIVES]

VERTEX_A: Final = Socket(key="vertex_a", kind=bpy.types.NodeSocketVector2D, description="First vertex offset over greater frame side", default_value=(0.0, 0.1))
VERTEX_B: Final = Socket(key="vertex_b", kind=bpy.types.NodeSocketVector2D, description="Second vertex offset over greater frame side", default_value=(-0.05 * sqrt(3.0), -0.05))
VERTEX_C: Final = Socket(key="vertex_c", kind=bpy.types.NodeSocketVector2D, description="Third vertex offset over greater frame side", default_value=(0.05 * sqrt(3.0), -0.05))
VERTEX_ROUNDNESS: Final = Socket(key="roundness", kind=bpy.types.NodeSocketFloatFactor, description="Vertex rounding over incircle radius")
ARM_LENGTH: Final = Socket(key="length", kind=bpy.types.NodeSocketFloat, description="Arm-to-arm length over greater frame side", min_value=0.0, default_value=0.2)
ARM_WIDTH: Final = Socket(key="thickness", kind=bpy.types.NodeSocketFloatFactor, description="Bar width over length", default_value=0.3)
ARM_ASPECT: Final = Socket(key="aspect", kind=bpy.types.NodeSocketFloat, description="Horizontal over vertical arm length", min_value=0.0, default_value=1.0)
ARM_ROUNDNESS: Final = Socket(key="roundness", kind=bpy.types.NodeSocketFloatFactor, description="Corner radius over arm half width")
LOBES: Final = Socket(key="height", kind=bpy.types.NodeSocketFloat, description="Tip-to-lobe height over greater frame side", min_value=0.0, default_value=0.2)
SEGMENT_LENGTH: Final = Socket(key="length", kind=bpy.types.NodeSocketFloat, description="Full length over greater frame side", min_value=0.0, default_value=0.4)
SEGMENT_WIDTH: Final = Socket(key="thickness", kind=bpy.types.NodeSocketFloat, description="Line width over greater frame side", min_value=0.0, default_value=0.005)
SEGMENT_START: Final = Socket(key="start", kind=bpy.types.NodeSocketFloatFactor, description="Line start along length")
SEGMENT_END: Final = Socket(key="end", kind=bpy.types.NodeSocketFloatFactor, description="Line end along length", default_value=1.0)
COMPLETION: Final = Socket(key="completion", kind=bpy.types.NodeSocketFloatFactor, description="Filled share of bar", default_value=0.5)
GROWTH: Final = Socket(key="growth", kind=bpy.types.NodeSocketMenu, description="Point the fill grows from", default_value=MenuItem.of(Growth.START).name, items=MenuItems.of(Growth).items)
CELL_WIDTH: Final = Socket(key="cell_width", kind=bpy.types.NodeSocketFloat, description="Horizontal spacing over greater frame side", min_value=0.0, default_value=0.1)
CELL_HEIGHT: Final = Socket(key="cell_height", kind=bpy.types.NodeSocketFloat, description="Vertical spacing over greater frame side", min_value=0.0, default_value=0.1)
LINE: Final = Socket(key="line", kind=bpy.types.NodeSocketFloat, description="Line width over greater frame side", min_value=0.0, default_value=0.002)
COURSE: Final = Socket(key="offset", kind=bpy.types.NodeSocketFloatFactor, description="Course shift over cell width")
RADIUS: Final = Socket(key="radius", kind=bpy.types.NodeSocketFloat, description="Distance from center to outer vertex", min_value=0.0, default_value=0.2)
SIDES: Final = Socket(key="sides", kind=bpy.types.NodeSocketInt, description="Outer vertices", min_value=3, default_value=5)
INSET: Final = Socket(key="inset", kind=bpy.types.NodeSocketFloatFactor, description="Side midpoint pull toward center")
TIP_ROUNDNESS: Final = Socket(key="roundness", kind=bpy.types.NodeSocketFloatFactor, description="Vertex rounding radius over outer radius")
BAND: Final = Socket(key="thickness", kind=bpy.types.NodeSocketFloatFactor, description="Band width over shorter half extent", default_value=0.1)
GRID: Final = Interface(inputs=(CELL_WIDTH, CELL_HEIGHT, LINE, COURSE))
BOX: Final = InterfacePanel.of("box", Interface(inputs=(WIDTH, HEIGHT, ROUNDNESS)), description="Rectangle with rounded corners")
ELLIPSE: Final = InterfacePanel.of("ellipse", Interface(inputs=(WIDTH, HEIGHT, EXPONENT)), description="Ellipse inside width and height")
TRIANGLE: Final = InterfacePanel.of("triangle", Interface(inputs=(VERTEX_A, VERTEX_B, VERTEX_C, VERTEX_ROUNDNESS)), description="Triangle with vertices offset from figure position")
CROSS: Final = InterfacePanel.of("cross", Interface(inputs=(ARM_LENGTH, ARM_WIDTH, ARM_ASPECT, ARM_ROUNDNESS)), description="Plus sign of two crossing bars, an X when turned 45 degrees")
HEART: Final = InterfacePanel.of("heart", Interface(inputs=(LOBES,)), description="Heart centered on figure position")
SEGMENT: Final = InterfacePanel.of("segment", Interface(inputs=(SEGMENT_LENGTH, SEGMENT_WIDTH, SEGMENT_START, SEGMENT_END)), description="Round-capped line drawn between two shares of its length")
BAR: Final = InterfacePanel.of(
    "bar", Interface(inputs=(WIDTH, HEIGHT, ROUNDNESS, COMPLETION, GROWTH)).defaulted({WIDTH.key: 0.8, HEIGHT.key: 0.05}), description="Rounded box filled to a completion share"
)
GRID_LINES: Final = InterfacePanel.of("grid", GRID, description="Lattice lines through figure position, every second course shifted")
POLYGON: Final = InterfacePanel.of("polygon", Interface(inputs=(RADIUS, SIDES, INSET, TIP_ROUNDNESS)), description="Regular polygon or inset star with rounded vertices")
RING: Final = InterfacePanel.of("ring", Interface(inputs=(WIDTH, HEIGHT, EXPONENT, BAND)), description="Band inside a superellipse boundary")
PRIMITIVES: Final = Interface(panels=(BOX, ELLIPSE, TRIANGLE, CROSS, HEART, SEGMENT, BAR, GRID_LINES, POLYGON, RING))

# --- [FIGURES]

PRIMITIVE: Final = Socket(key="primitive", kind=bpy.types.NodeSocketMenu, description="Figure drawn about position", items=PRIMITIVES.menu.items)
POSITION: Final = Socket(key="position", kind=bpy.types.NodeSocketVector2D, description="Center in frame fractions", default_value=(0.5, 0.5))
ROTATION: Final = Socket(key="rotation", kind=bpy.types.NodeSocketFloatAngle, description="Counterclockwise turn about position")
FIT: Final = Socket(key="fit_short_side", kind=bpy.types.NodeSocketBool, description="Measure lengths against shorter frame side")
PLACEMENT: Final = Interface(inputs=(PRIMITIVE, POSITION, ROTATION, FIT), panels=PRIMITIVES.panels)

# --- [REGIONS]

OPERATION: Final = Socket(
    key="operation", kind=bpy.types.NodeSocketMenu, description="Union, base minus cutter, or overlap", default_value=MenuItem.of(Join.DIFFERENCE).name, items=MenuItems.of(Join).items
)
SMOOTHNESS: Final = Socket(key="smoothness", kind=bpy.types.NodeSocketFloat, description="Seam blend radius over greater frame side", min_value=0.0)
PROGRESS: Final = Socket(key="progress", kind=bpy.types.NodeSocketFloatFactor, description="Blend from start to end")
INSET_SHARE: Final = Socket(key="inset", kind=bpy.types.NodeSocketFloatFactor, description="Inset over fitted shorter half side")
APERTURE_ASPECT: Final = Socket(key="value", kind=bpy.types.NodeSocketFloat, description="Aperture width over height", min_value=0.0, default_value=2.39)
APERTURE: Final = InterfacePanel.of("aspect", Interface(inputs=(APERTURE_ASPECT,)), description="Aperture width over height, frame aspect when off", toggle=Some(True))

# --- [BOLTS]

BOLT_START: Final = Socket(key="start", kind=bpy.types.NodeSocketVector2D, description="Point bolt leaves in frame fractions", default_value=(0.2, 1.0))
BOLT_END: Final = Socket(key="end", kind=bpy.types.NodeSocketVector2D, description="Point bolt strikes in frame fractions", default_value=(0.6, 0.4))
THICKNESS: Final = Socket(key="thickness", kind=bpy.types.NodeSocketFloat, description="Channel width over greater frame side", min_value=0.0, default_value=0.004)
DISPLACEMENT: Final = Socket(key="displacement", kind=bpy.types.NodeSocketFloat, description="Midpoint offset over split segment", min_value=0.0, default_value=0.5)
FORK_REACH: Final = Socket(key="reach", kind=bpy.types.NodeSocketFloat, description="Fork length over bolt length", min_value=0.0, default_value=0.4)
SPREAD: Final = Socket(key="spread", kind=bpy.types.NodeSocketFloatAngle, description="Fork turn off bolt direction", min_value=0.0, max_value=tau / 6.0, default_value=0.5)
TAPER: Final = Socket(key="taper", kind=bpy.types.NodeSocketFloatFactor, description="Fork root width over channel width", default_value=0.5)
BOLT_CLOCK: Final = InterfacePanel.of(CLOCK.key, Clock(speed=24.0))
LIGHTNING: Final = InterfacePanel.of(
    "lightning",
    Interface(inputs=(BOLT_START, BOLT_END, THICKNESS, DISPLACEMENT, FORK_REACH, SPREAD, TAPER, SEED), panels=(BOLT_CLOCK,)),
    description="Jagged bolt between two frame points, forking from its first subdivision points",
)

# --- [GEOMETRY]

ORIGIN: Final = Socket(key="origin", kind=bpy.types.NodeSocketVector2D, description="Point the parameter grows from in frame fractions", default_value=(0.5, 0.5))
TURN: Final = Socket(key="angle", kind=bpy.types.NodeSocketFloatAngle, description="Turn of the parameter's axes")
LENGTH: Final = Socket(key="length", kind=bpy.types.NodeSocketFloat, description="Distance from first stop to last over greater frame side", min_value=0.0, default_value=1.0)
SWEEP: Final = Socket(key="sweep", kind=bpy.types.NodeSocketFloat, description="Chevron slope, 0 straight and 1 at 45 degrees", min_value=0.0)
REACH: Final = Socket(key="radius", kind=bpy.types.NodeSocketFloat, description="Distance to last stop over greater frame side", min_value=0.0, default_value=0.5)
ASPECT: Final = Socket(key="aspect", kind=bpy.types.NodeSocketFloat, description="Horizontal radius over vertical radius", min_value=0.0, default_value=1.0)
HALF_WIDTH: Final = Socket(key="width", kind=bpy.types.NodeSocketFloat, description="Horizontal distance to last stop", min_value=0.0, default_value=0.5)
HALF_HEIGHT: Final = Socket(key="height", kind=bpy.types.NodeSocketFloat, description="Vertical distance to last stop", min_value=0.0, default_value=0.5)
LINEAR: Final = InterfacePanel.of(
    "linear", Interface(inputs=(ORIGIN, TURN, LENGTH, SWEEP)).defaulted({ORIGIN.key: (0.0, 0.5)}), description="Bands across a direction from an origin, swept back into chevrons"
)
RADIAL: Final = InterfacePanel.of("radial", Interface(inputs=(ORIGIN, TURN, REACH, ASPECT)), description="Rings about an origin")
ANGULAR: Final = InterfacePanel.of("angular", Interface(inputs=(ORIGIN, TURN)), description="Sweep around an origin")
DIAMOND: Final = InterfacePanel.of("diamond", Interface(inputs=(ORIGIN, TURN, REACH)), description="Square rings about an origin")
RECTANGULAR: Final = InterfacePanel.of("rectangular", Interface(inputs=(ORIGIN, TURN, HALF_WIDTH, HALF_HEIGHT)), description="Rectangular rings with independent half extents")
GEOMETRIES: Final = Interface(panels=(LINEAR, RADIAL, ANGULAR, DIAMOND, RECTANGULAR))

# --- [PAINTS]

COLOR: Final = Socket(key="color", kind=bpy.types.NodeSocketColor, description="Scene-linear fill color", default_value=(1.0, 1.0, 1.0, 1.0))
GEOMETRY: Final = Socket(key="geometry", kind=bpy.types.NodeSocketMenu, description="Band shape", default_value=LINEAR.title, items=GEOMETRIES.menu.items)
EXTENSION: Final = Socket(key="extension", kind=bpy.types.NodeSocketMenu, description="Parameter past ramp ends", default_value=MenuItem.of(Border.CLAMP).name, items=BORDERS.items)
PHASE: Final = Socket(key="phase", kind=bpy.types.NodeSocketFloatAngle, description="Profile phase offset")
WAVE_CLOCK: Final = InterfacePanel.of(CLOCK.key, Clock(speed=0.0))
WAVE: Final = InterfacePanel.of("wave", Interface(inputs=(*PROFILE.inputs, PHASE), panels=(WAVE_CLOCK,)), description="Periodic profile of the parameter traveling with the clock", toggle=Some(False))
TOP_LEFT: Final = Socket(key="top_left", kind=bpy.types.NodeSocketColor, description="Scene-linear top left color", default_value=(1.0, 1.0, 1.0, 1.0))
TOP_RIGHT: Final = Socket(key="top_right", kind=bpy.types.NodeSocketColor, description="Scene-linear top right color", default_value=(0.0, 0.0, 0.0, 1.0))
BOTTOM_RIGHT: Final = Socket(key="bottom_right", kind=bpy.types.NodeSocketColor, description="Scene-linear bottom right color", default_value=(1.0, 1.0, 1.0, 1.0))
BOTTOM_LEFT: Final = Socket(key="bottom_left", kind=bpy.types.NodeSocketColor, description="Scene-linear bottom left color", default_value=(0.0, 0.0, 0.0, 1.0))
PATTERN: Final = Socket(
    key="pattern",
    kind=bpy.types.NodeSocketMenu,
    description="Cell colors alternating or drawn from the seed",
    default_value=MenuItem.of(CellPattern.CHECKER).name,
    items=MenuItems.of(CellPattern).items,
)
FIRST: Final = Socket(key="first", kind=bpy.types.NodeSocketColor, description="Scene-linear first cell color", default_value=(0.0, 0.0, 0.0, 1.0))
SECOND: Final = Socket(key="second", kind=bpy.types.NodeSocketColor, description="Scene-linear second cell color", default_value=(1.0, 1.0, 1.0, 1.0))
MORTAR: Final = Socket(key="mortar_color", kind=bpy.types.NodeSocketColor, description="Scene-linear mortar color", default_value=(1.0, 1.0, 1.0, 1.0))
LATTICE: Final = InterfacePanel.of("grid", GRID, description="Cell lattice, every second course shifted")
SOLID: Final = InterfacePanel.of("solid", Interface(inputs=(COLOR,)), description="One scene-linear color")
GRADIENT: Final = InterfacePanel.of(
    "gradient", Interface(inputs=(GEOMETRY, EXTENSION), panels=(*GEOMETRIES.panels, WAVE)), description="Colors along a geometric parameter with optional periodic motion"
)
CORNERS: Final = InterfacePanel.of(
    "corners", Interface(inputs=(TOP_LEFT, TOP_RIGHT, BOTTOM_RIGHT, BOTTOM_LEFT)), description="Four scene-linear corner colors interpolated across frame with smootherstep"
)
CELLS: Final = InterfacePanel.of("cells", Interface(inputs=(PATTERN, FIRST, SECOND, MORTAR, SEED), panels=(LATTICE,)), description="Alternating or seeded cell colors with separate mortar color")
PAINTS: Final = Interface(panels=(SOLID, GRADIENT, CORNERS, CELLS))
PAINT: Final = Socket(key="paint", kind=bpy.types.NodeSocketMenu, description="Fill paint", default_value=SOLID.title, items=PAINTS.menu.items)
FILL: Final = InterfacePanel.of("fill", Interface(inputs=(PAINT,), panels=PAINTS.panels), description="Color covering field", toggle=Some(True))

# --- [OUTLINE]

RING_WIDTH: Final = Socket(key="width", kind=bpy.types.NodeSocketFloat, description="Ring width over greater frame side", min_value=0.0, default_value=0.01)
GAP: Final = Socket(key="offset", kind=bpy.types.NodeSocketFloat, description="Gap between region and ring over greater frame side", min_value=0.0)
RING_COLOR: Final = Socket(key="color", kind=bpy.types.NodeSocketColor, description="Scene-linear ring color", default_value=(1.0, 0.0, 0.0, 1.0))
OUTLINE: Final = InterfacePanel.of("outline", Interface(inputs=(RING_WIDTH, GAP, RING_COLOR)), description="Ring outside field", toggle=Some(False))
FRAME: Final = MenuItem(name="Frame", description="Whole frame")
SOFTNESS: Final = Socket(key="softness", kind=bpy.types.NodeSocketFloat, description="Edge ramp past one pixel over greater frame side", min_value=0.0)
ROUGHNESS: Final = Socket(key="roughness", kind=bpy.types.NodeSocketFloat, description="Edge displacement amplitude", min_value=0.0)
INVERT: Final = Socket(key="invert", kind=bpy.types.NodeSocketBool, description="Fill outside field")

# --- [MODELS] ---------------------------------------------------------------------------


class Shapes(CompositorRecord, frozen=True, kw_only=True):
    """Paints distance-field shapes and gradients over frame with their light, holding the bolt depth and forks, the gradient ramp, the edge noise, and the emitted spectrum."""

    # --- [SETTINGS]

    depth: Annotated[int, msgspec.Meta(ge=1)] = 5
    branches: Annotated[int, msgspec.Meta(ge=0)] = 3
    ramp: Ramp = Ramp()
    edge_noise: Basis = Perlin(texture=Noise(noise_dimensions="4D", noise_type="RIDGED_MULTIFRACTAL", scale=2.5, detail=15.0, roughness=0.9, gain=74.5, distortion=1.9))
    emission: Emission = Emission(spectrum=Tint())

    # --- [RENDERING]

    requested = staticmethod(precise)

    # --- [LIGHT]

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        """Returns the selected region's fill, outline, and emitted light with their coverage as alpha, its grown coverages under one noisy boundary, the whole frame covered under `Frame`."""
        frame, ring = shell.space, partial(shell.input, OUTLINE)
        base, cutter, seam = figured(shell, frame, BOOLEAN, BASE), figured(shell, frame, BOOLEAN, CUTTER), shell.input(BOOLEAN, SMOOTHNESS)
        extent = frame.extent
        aspect = switched(shell.input(WINDOW, APERTURE), extent["X"] / extent["Y"], shell.input(WINDOW, APERTURE, APERTURE_ASPECT))
        width = math("MINIMUM", extent["Y"] * aspect, extent["X"])
        height = width / aspect
        margin = math("MINIMUM", width, height) * shell.input(WINDOW, INSET_SHARE)

        bolt, family, span = partial(shell.input, LIGHTNING), stream(Shapes, LIGHTNING.key), 2**self.depth
        time = clocked(shell.input, LIGHTNING.panel(BOLT_CLOCK.key)) * 2.0
        radius = bolt(THICKNESS) * 0.5
        start, end = bolt(BOLT_START) * frame.extent, bolt(BOLT_END) * frame.extent
        seed, displacement = bolt(SEED), bolt(DISPLACEMENT)

        def subdivided(first: Expr, last: Expr, radii: Expr, offset: int) -> Bounded:
            return Bounded.of(channel(self.depth)(frame.point, first, last, radii, float(family + offset), time, seed, displacement))

        @cache
        def vertex(index: int) -> Expr:
            low = index & -index
            return start if index == 0 else end if index == span else bisection(vertex(index - low), vertex(index + low), float(family + index), time, seed, displacement)

        def fork(index: int) -> Bounded:
            level = (index + 1).bit_length()
            cell, remainder = divmod((2 * (index + 1 - 2 ** (level - 1)) + 1) * span, 2**level)
            offset = span + index * (span + 2)
            root = mixed(remainder / 2**level, vertex(cell), vertex(cell + 1))
            angle = (drawn(float(family + offset), time, seed) * 0.5 + 1.0) * bolt(SPREAD) * (-1.0 if index % 2 else 1.0)
            tip = root + vector("SCALE", rotated(end - start, angle), (drawn(float(family + offset + 1), time, seed) * 0.5 + 1.0) * bolt(FORK_REACH))
            return subdivided(root, tip, xyz(radius * bolt(TAPER)), offset + 2)

        regions: dict[MenuItem, Term] = {
            FRAME: (0.0, 0.0, 0.0),
            FIGURE.item: figured(shell, frame, FIGURE).packed,
            BOOLEAN.item: Bounded.of(shell.menu(BOOLEAN, OPERATION, cases={MenuItem.of(join): base.joined(cutter, seam, join).packed for join in Join})).packed,
            MORPH.item: figured(shell, frame, MORPH, START).morphed(figured(shell, frame, MORPH, END), shell.input(MORPH, PROGRESS)).packed,
            LIGHTNING.item: reduce(Bounded.nearer, (fork(index) for index in range(self.branches)), subdivided(start, end, xyz(radius, radius), 0)).packed,
            WINDOW.item: box(frame.point - extent * 0.5, width - margin, height - margin, shell.input(WINDOW, ROUNDNESS)).packed,
        }
        selection = shell.menu(FIELD, cases=regions)
        region = Bounded.of(selection)
        invert, softness, pixel = shell.input(INVERT), shell.input(SOFTNESS), 1.0 / frame.greater
        ((noise, _),) = textured(shell, EDGE_NOISE, self.edge_noise, frame.point, 0.0, shell.input(SEED), streams=(stream(Shapes.edge_noise),))
        displaced = region.distance - (noise * 2.0 - 1.0) * shell.input(ROUGHNESS)
        signed = switched(invert, displaced, -displaced)
        whole = selection.at(FRAME.name)
        grown, inner, outer = (
            switched(whole, switched(invert, coverage(signed, Some(region.width), softness, pixel, growth), coverage(signed, NOTHING, softness, pixel, growth)), 1.0 - invert)
            for growth in (0.0, ring(GAP), ring(GAP) + ring(RING_WIDTH))
        )

        def read(*path: Step) -> Expr:
            return shell.input(FILL, *path)

        def parameter(panel: InterfacePanel, geometry: Callable[[Expr, Callable[[Socket], Expr]], Expr]) -> Expr:
            at = partial(read, GRADIENT, panel)
            return geometry(turned(frame, at(ORIGIN), at(TURN)), at)

        geometries = {
            LINEAR.item: parameter(LINEAR, lambda local, at: linear(local, at(LENGTH), at(SWEEP))),
            RADIAL.item: parameter(RADIAL, lambda local, at: radial(local, at(REACH), at(ASPECT))),
            ANGULAR.item: parameter(ANGULAR, lambda local, _at: angular(local)),
            DIAMOND.item: parameter(DIAMOND, lambda local, at: diamond(local, at(REACH))),
            RECTANGULAR.item: parameter(RECTANGULAR, lambda local, at: rectangular(local, at(HALF_WIDTH), at(HALF_HEIGHT))),
        }
        coordinate = shell.menu(FILL, GRADIENT, GEOMETRY, cases=geometries)
        wave = partial(read, GRADIENT, WAVE)
        (waved,) = profiled(wave, (coordinate + (wave(PHASE) / tau - clocked(shell.input, FILL.panel(GRADIENT.key, WAVE.key, WAVE_CLOCK.key))),))
        extended, inside = folded(read(GRADIENT, EXTENSION), switched(read(GRADIENT, WAVE), coordinate, waved))
        ramp = Expr(kind=bpy.types.ShaderNodeValToRGB, inputs=(("Fac", extended),), content=Some(self.ramp), socket="Color", socket_type=bpy.types.NodeSocketColor)
        graded = ramp.keyed(item_key(FILL.key, GRADIENT.key, Shapes.ramp))
        across, up = (MapRange(interpolation_type="SMOOTHERSTEP").node(frame.fraction[axis]) for axis in ("X", "Y"))
        distance, cell, thickness = gridded(partial(read, CELLS, LATTICE), frame.point)
        weight = shell.menu(
            FILL,
            CELLS,
            PATTERN,
            cases={
                MenuItem.of(CellPattern.CHECKER): (cell["X"] + cell["Y"]) % 2.0,
                MenuItem.of(CellPattern.RANDOM): hashed(read(CELLS, SEED), float(stream(Shapes, CELLS.key)), cell["X"], cell["Y"])["Red"],
            },
        )
        paints = {
            SOLID.item: read(SOLID, COLOR),
            GRADIENT.item: graded,
            CORNERS.item: mixed(up, mixed(across, read(CORNERS, BOTTOM_LEFT), read(CORNERS, BOTTOM_RIGHT)), mixed(across, read(CORNERS, TOP_LEFT), read(CORNERS, TOP_RIGHT))),
            CELLS.item: mixed(coverage(distance, Some(thickness), 0.0, 1.0 / frame.greater), mixed(weight, read(CELLS, FIRST), read(CELLS, SECOND)), read(CELLS, MORTAR)),
        }
        tint = shell.menu(FILL, PAINT, cases=paints)
        field = grown.keyed("shape_field")
        filled = switched(shell.input(FILL), 0.0, field * switched(tint.at(GRADIENT.title), 1.0, graded.at("Alpha") * inside))
        outlined = switched(shell.input(OUTLINE), 0.0, outer - inner)

        def summed(lights: tuple[Expr, ...]) -> Expr:
            light = vector("SCALE", tint, filled) + vector("SCALE", ring(RING_COLOR), outlined) + switched(shell.input(EMISSION), (0.0, 0.0, 0.0), vector("SCALE", lights[0], field))
            return with_alpha(light, filled + outlined)

        return emitted(shell, EMISSION, self.emission, (field,)).map(summed)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PANELS]


def figure(key: str, primitive: InterfacePanel, description: str, position: tuple[float, float] = (0.5, 0.5)) -> InterfacePanel:
    """Figure panel at `key`: its primitive menu defaulting to `primitive`, its placement, and one panel per primitive."""
    return InterfacePanel.of(key, PLACEMENT.defaulted({PRIMITIVE.key: primitive.title, POSITION.key: position}), description=description)


# --- [FIELDS]


def gridded(read: Callable[[Socket], Expr], point: Expr) -> tuple[Expr, Expr, Expr]:
    """Returns the lattice distance, cell index, and line width of a `GRID` panel at a point, every second course shifted."""
    thickness = read(LINE)
    distance, cell = lattice(point, read(CELL_WIDTH), read(CELL_HEIGHT), read(COURSE), thickness)
    return distance, cell, thickness


def figured(shell: GraphInputs, frame: FrameSpace, *path: Step) -> Bounded:
    """Returns the field of the figure panel a path ends at, its primitive placed, turned, and measured against the greater or shorter frame side."""

    def read(*steps: Step) -> Expr:
        return shell.input(*path, *steps)

    scale = switched(read(FIT), 1.0, shorter(frame.extent))
    point = turned(frame, read(POSITION), read(ROTATION)) / scale
    width, height, completion = read(BAR, WIDTH), read(BAR, HEIGHT), read(BAR, COMPLETION)
    clips = {
        Growth.START: point["X"] - math("MULTIPLY_ADD", completion, 2.0, -1.0) * width * 0.5,
        Growth.CENTER: abs(point["X"]) - completion * width * 0.5,
        Growth.EDGES: (1.0 - completion) * width * 0.5 - abs(point["X"]),
    }
    clip = shell.menu(*path, BAR, GROWTH, cases={MenuItem.of(growth): held for growth, held in clips.items()})
    filled = width * completion
    bar = Bounded(
        distance=math("MAXIMUM", box(point, width, height, read(BAR, ROUNDNESS)).distance, clip), width=math("MINIMUM", switched(clip.at(MenuItem.of(Growth.EDGES).name), filled, filled * 0.5), height)
    )
    lines = gridded(partial(read, GRID_LINES), point)
    cases = {
        BOX.item: box(point, read(BOX, WIDTH), read(BOX, HEIGHT), read(BOX, ROUNDNESS)),
        ELLIPSE.item: ellipse(point, read(ELLIPSE, WIDTH), read(ELLIPSE, HEIGHT), read(ELLIPSE, EXPONENT)),
        TRIANGLE.item: triangle(point, read(TRIANGLE, VERTEX_A), read(TRIANGLE, VERTEX_B), read(TRIANGLE, VERTEX_C), read(TRIANGLE, VERTEX_ROUNDNESS)),
        CROSS.item: cross(point, read(CROSS, ARM_LENGTH), read(CROSS, ARM_WIDTH), read(CROSS, ARM_ASPECT), read(CROSS, ARM_ROUNDNESS)),
        HEART.item: heart(point, read(HEART, LOBES)),
        SEGMENT.item: line(point, read(SEGMENT, SEGMENT_LENGTH), read(SEGMENT, SEGMENT_WIDTH), read(SEGMENT, SEGMENT_START), read(SEGMENT, SEGMENT_END)),
        BAR.item: bar,
        GRID_LINES.item: Bounded(distance=lines[0], width=lines[2]),
        POLYGON.item: polygon(point, read(POLYGON, RADIUS), read(POLYGON, SIDES), read(POLYGON, INSET), read(POLYGON, TIP_ROUNDNESS)),
        RING.item: ellipse(point, read(RING, WIDTH), read(RING, HEIGHT), read(RING, EXPONENT)).ring(read(RING, BAND)),
    }
    return Bounded.of(shell.menu(*path, PRIMITIVE, cases={item: case.packed for item, case in cases.items()}) * scale)


# --- [BOLTS]


def drawn(family: Scalar, time: Scalar, seed: Scalar) -> Expr:
    """Signed uniform draw in [-1, 1) per draw family, held time, and seed."""
    return math("MULTIPLY_ADD", hashed(seed, family, math("FLOOR", time))["Red"], 2.0, -1.0)


@grouped(kind=bpy.types.CompositorNodeTree)
def bisection(start: Point, end: Point, family: Scalar, time: Scalar, seed: Scalar, displacement: Scalar) -> Expr:
    """Midpoint of a bolt segment pushed along its normal by a signed draw."""
    return mixed(0.5, start, end) + rotated(end - start, tau / 4.0) * (drawn(family, time, seed) * displacement)


@cache
def channel(depth: int) -> Group[[Point, Point, Point, Point, Scalar, Scalar, Scalar, Scalar]]:
    """Bolt channel group of `depth` levels, each splitting at a drawn midpoint between end radii in `radii` X and Y, its field packed."""

    def body(point: Point, start: Point, end: Point, radii: Point, family: Scalar, time: Scalar, seed: Scalar, displacement: Scalar) -> Expr:
        match depth:
            case 0:
                return stroke(point, start, end, radii["X"], radii["Y"]).packed
            case _:
                half = float(2 ** (depth - 1))
                split = bisection(start, end, math("ADD", family, half), time, seed, displacement)
                middle = mixed(0.5, radii["X"], radii["Y"])
                lower = channel(depth - 1)
                left = Bounded.of(lower(point, start, split, xyz(radii["X"], middle), family, time, seed, displacement))
                return left.nearer(Bounded.of(lower(point, split, end, xyz(middle, radii["Y"]), math("ADD", family, half), time, seed, displacement))).packed

    return grouped(kind=bpy.types.CompositorNodeTree, key=Some(item_key(LIGHTNING.key, "channel", depth)))(body)


# --- [COMPOSITION] ----------------------------------------------------------------------

FIGURE: Final = figure("figure", ELLIPSE, "Primitive placed and turned on frame")
BASE: Final = figure("base", BOX, "First figure to combine")
CUTTER: Final = figure("cutter", ELLIPSE, "Figure joined with base", (0.6, 0.5))
START: Final = figure("start", BOX, "Figure shown at progress 0")
END: Final = figure("end", ELLIPSE, "Figure shown at progress 1")
BOOLEAN: Final = InterfacePanel.of("boolean", Interface(inputs=(OPERATION, SMOOTHNESS), panels=(BASE, CUTTER)), description="Two figures joined with a smooth seam")
MORPH: Final = InterfacePanel.of("morph", Interface(inputs=(PROGRESS,), panels=(START, END)), description="Blend from one figure's field to another's")
WINDOW: Final = InterfacePanel.of("window", Interface(inputs=(INSET_SHARE, ROUNDNESS), panels=(APERTURE,)), description="Centered aspect-fitted aperture with inset and rounded corners")

FIELD: Final = Socket(
    key="field",
    kind=bpy.types.NodeSocketMenu,
    description="Region paint and light fill",
    default_value=FIGURE.title,
    items=(FRAME, *(panel.item for panel in (FIGURE, BOOLEAN, MORPH, LIGHTNING, WINDOW))),
)
EMISSION: Final = emission("emission", Shapes().emission, "Light the field adds", Some(False))
EDGE_NOISE: Final = bases("edge_noise", Shapes().edge_noise, "Texture displacing field before coverage")
shapes: Final = CompositorEffect(
    Shapes,
    interface=Interface(inputs=(FIELD, SOFTNESS, ROUGHNESS, SEED, INVERT), panels=(FIGURE, BOOLEAN, MORPH, LIGHTNING, WINDOW, FILL, OUTLINE, EMISSION, EDGE_NOISE)),
    mix=Mix.RESULT,
    scale=EffectScale.BROAD,
    synonyms=(
        "shape",
        "sdf",
        "rectangle",
        "circle",
        "ellipse",
        "polygon",
        "star",
        "heart",
        "cross",
        "progress bar",
        "gradient",
        "checker",
        "grid",
        "lightning",
        "bolt",
        "window",
        "letterbox",
        "outline",
        "fill",
    ),
    main=path_key(FIGURE, ELLIPSE, WIDTH),
    usual=(0.1, 0.8),
    derives=(timing,),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Shapes", "shapes"]
