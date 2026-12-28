"""Signed distance fields and periodic profiles over the compositor frame."""

from collections.abc import Callable
from enum import Enum
import functools
from itertools import starmap
from math import pi, tau
from typing import Final, get_args, Self, TYPE_CHECKING

import bpy
from expression import Option, option
import msgspec

from rasm.compositing.operations.coordinates import FrameSpace
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.nodes.expressions import array_api
from rasm.nodes.expressions.conditions import compare, menu_switches, switch, where
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, mix, vector_math, vector_rotate
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.interfaces.sockets import Socket
from rasm.rasters.arithmetic import periodic, WaveProfile

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

WAVE_PROFILE: Final = Descriptor.of(bpy.types.ShaderNodeTexWave, ("wave_profile",), bpy.types.EnumProperty).prop
PROFILE_SOCKET: Final = Socket(
    key="profile", kind=bpy.types.NodeSocketMenu, description="Periodic profile of each cycle", default_value=WAVE_PROFILE.enum_items[WAVE_PROFILE.default].name, items=MenuItems.of(WAVE_PROFILE).items
)
STEPS_SOCKET: Final = Socket(key="steps", kind=bpy.types.NodeSocketInt, description="Levels each cycle holds past its first, continuous at 0 and a square wave at 1 over Saw", min_value=0)
PROFILE: Final = Interface(inputs=(PROFILE_SOCKET, STEPS_SOCKET))

# --- [TYPES] ----------------------------------------------------------------------------


class Join(Enum):
    """Smooth boolean of two regions, valued by signs and width Math operation."""

    _value_: tuple[float, float, "rna_enums.NodeMathItems | None"]
    UNION = (1.0, 1.0, "MAXIMUM")
    DIFFERENCE = (-1.0, 1.0, None)
    INTERSECTION = (-1.0, -1.0, "MINIMUM")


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
        return combine_xyz(self.distance, self.width)

    def nearer(self, other: Self) -> Self:
        """Keeps per pixel whichever field lies nearer, with its width."""
        closer = other.distance < self.distance
        return type(self)(distance=where(closer, other.distance, self.distance), width=where(closer, other.width, self.width))

    def joined(self, other: Self, seam: Input[float], join: Join) -> Self:
        """Joins both regions through a quadratic smooth minimum of the signed fields."""
        outer, inner, widest_op = join.value
        left, right = self.distance * outer, other.distance * inner
        overlap = math("MAXIMUM", math("SUBTRACT", seam, abs(left - right)), 0.0)
        width = option.of_optional(widest_op).map(lambda operation: math(operation, self.width, other.width)).default_value(self.width)
        return type(self)(distance=(math("MINIMUM", left, right) - overlap * overlap / math("MULTIPLY", seam, 4.0)) * outer, width=width)

    def morphed(self, other: Self, share: Input[float]) -> Self:
        """Blends this field toward the other by `share`."""
        return type(self)(distance=mix(share, self.distance, other.distance), width=mix(share, self.width, other.width))

    def ring(self, thickness: Input[float]) -> Self:
        """Band inside the boundary `thickness` times a quarter of the narrowest width deep."""
        half = self.width * thickness * 0.25
        return type(self)(distance=abs(self.distance + half) - half, width=half * 2.0)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [ROTATION]


def turned(frame: FrameSpace, origin: Input, angle: Input[float]) -> Expr:
    """Returns the frame position about an origin in frame fractions, turned back through angle."""
    return vector_rotate(frame.point - vector_math("MULTIPLY", origin, frame.extent), angle, inverted=True)


# --- [REGIONS]


def box(point: Expr, width: Input[float], height: Input[float], roundness: Input[float]) -> Bounded:
    """Rounded box of full sides, corner radius over the shorter half side."""
    narrow = math("MINIMUM", width, height)
    radius = narrow * roundness * 0.5
    corner = abs(point) - (combine_xyz(width, height) * 0.5 - radius * (1.0, 1.0, 0.0))
    inside = math("MINIMUM", math("MAXIMUM", corner["X"], corner["Y"]), 0.0)
    return Bounded(distance=vector_math("LENGTH", vector_math("MAXIMUM", corner, (0.0, 0.0, 0.0))) + inside - radius, width=narrow)


def stroke(point: Expr, start: Expr, end: Expr, first: Input[float], last: Input[float]) -> Bounded:
    """Segment from start to end with its radius interpolated from `first` to `last`."""
    chord = end - start
    fraction = math("DIVIDE", vector_math("DOT_PRODUCT", point - start, chord), vector_math("DOT_PRODUCT", chord, chord), clamp=True)
    radius = mix(fraction, first, last)
    return Bounded(distance=vector_math("LENGTH", point - (start + vector_math("SCALE", chord, fraction))) - radius, width=radius * 2.0)


def ellipse(point: Expr, width: Input[float], height: Input[float], exponent: Input[float]) -> Bounded:
    """Superellipse inside full sides, a diamond at exponent 1 and an ellipse at 2."""
    half = combine_xyz(width, height) * 0.5
    normalized = abs(point / half)
    powers = normalized**exponent
    level = (powers["X"] + powers["Y"]) ** math("DIVIDE", 1.0, exponent)
    slope = vector_math("LENGTH", normalized ** math("SUBTRACT", exponent, 1.0) / half * level ** math("SUBTRACT", 1.0, exponent))
    narrow = math("MINIMUM", width, height)
    centered = compare("EQUAL", vector_math("LENGTH", point), 0.0, data_type=bpy.types.NodeSocketFloat, epsilon=0.0)
    return Bounded(distance=where(centered, narrow * -0.5, (level - 1.0) / slope), width=narrow)


def cross(point: Expr, length: Input[float], thickness: Input[float], aspect: Input[float], roundness: Input[float]) -> Bounded:
    """Plus sign of two rounded bars, horizontal arms `aspect` times the vertical."""
    bar = math("MULTIPLY", length, thickness)
    across, up = box(point, math("MULTIPLY", length, aspect), bar, roundness), box(point, bar, length, roundness)
    return Bounded(distance=math("MINIMUM", across.distance, up.distance), width=math("MAXIMUM", across.width, up.width))


def triangle(point: Expr, a: Input, b: Input, c: Input, roundness: Input[float]) -> Bounded:
    """Triangle of three vertices rounded toward its incenter by a share of the incircle radius."""
    corners = (a, b, c)
    lengths = tuple(vector_math("DISTANCE", corners[(index + 1) % 3], corners[(index + 2) % 3]) for index in range(3))
    doubled_area = vector_math("LENGTH", vector_math("CROSS_PRODUCT", vector_math("SUBTRACT", b, a), vector_math("SUBTRACT", c, a)))
    perimeter = sum(lengths[1:], lengths[0])
    weighted = tuple(vector_math("SCALE", corner, length) for corner, length in zip(corners, lengths))
    center = sum(weighted[1:], weighted[0]) / perimeter
    share = switch(doubled_area > 0.0, 0.0, roundness)
    incircle = doubled_area / perimeter
    vertices = tuple(mix(share, corner, center) for corner in corners)
    edges = tuple(zip(vertices, (*vertices[1:], vertices[0])))

    def crossing(start: Expr, end: Expr) -> Expr:
        straddled = abs((start["Y"] > point["Y"]) - (end["Y"] > point["Y"]))
        return straddled * (point["X"] < math("MULTIPLY_ADD", (point["Y"] - start["Y"]) / (end["Y"] - start["Y"]), end["X"] - start["X"], start["X"]))

    nearest = functools.reduce(lambda held, distance: math("MINIMUM", held, distance), (stroke(point, start, end, 0.0, 0.0).distance for start, end in edges))
    first, *rest = starmap(crossing, edges)
    return Bounded(distance=where(sum(rest, first) % 2.0, -nearest, nearest) - incircle * roundness, width=incircle * 2.0)


def polygon(point: Expr, radius: Input[float], sides: Input[float], inset: Input[float], roundness: Input[float]) -> Bounded:
    """Regular polygon of `sides` outer vertices, midpoints pulled toward center into a star by `inset`."""
    rounding = math("MULTIPLY", radius, roundness)
    outer = math("SUBTRACT", radius, rounding)
    sector = math("DIVIDE", pi, sides)
    inner = outer * math("SUBTRACT", 1.0, inset) * math("COSINE", sector)
    turn = abs(math("FLOORED_MODULO", math("ARCTAN2", point["X"], point["Y"]) + sector, sector * 2.0) - sector)
    folded_point = vector_math("SCALE", combine_xyz(math("SINE", turn), math("COSINE", turn)), vector_math("LENGTH", point))
    tip, edge_pt = combine_xyz(0.0, outer), vector_math("SCALE", combine_xyz(math("SINE", sector), math("COSINE", sector)), inner)
    chord = edge_pt - tip
    distance = stroke(folded_point, tip, edge_pt, 0.0, 0.0).distance
    return Bounded(distance=where(chord["X"] * (folded_point["Y"] - outer) - chord["Y"] * folded_point["X"] < 0.0, -distance, distance) - rounding, width=(inner + rounding) * 2.0)


def heart(point: Expr, height: Input[float]) -> Bounded:
    """Heart of a tip-to-lobe height centered on the point's origin."""
    lobe = 2.0**0.5 / 4.0
    span = 0.75 + lobe
    scale = math("DIVIDE", height, span)
    located = point / scale + (0.0, span / 2.0, 0.0)
    folded_pt = combine_xyz(abs(located["X"]), located["Y"])
    total = folded_pt["X"] + folded_pt["Y"]
    tip = vector_math("LENGTH", folded_pt - math("MAXIMUM", total, 0.0) * 0.5 * (1.0, 1.0, 0.0))
    lower = math("MINIMUM", vector_math("LENGTH", folded_pt - (0.0, 1.0, 0.0)), tip) * math("SIGN", folded_pt["X"] - folded_pt["Y"])
    return Bounded(distance=where(total > 1.0, vector_math("LENGTH", folded_pt - (0.25, 0.75, 0.0)) - lobe, lower) * scale, width=scale * span)


def line(point: Expr, length: Input[float], thickness: Input[float], start: Input[float], end: Input[float]) -> Bounded:
    """Round-capped horizontal line drawn between two shares of a centered length."""
    first, last = combine_xyz((math("MINIMUM", start, end) - 0.5) * length), combine_xyz((math("MAXIMUM", start, end) - 0.5) * length)
    radius = math("MULTIPLY", thickness, 0.5)
    return stroke(point, first, last, radius, radius)


def lattice(point: Expr, width: Input[float], height: Input[float], offset: Input[float], thickness: Input[float]) -> tuple[Expr, Expr]:
    """Returns mortar distance and integer cell coordinate of a lattice, every second course shifted by `offset` cells."""
    course = math("FLOOR", point["Y"] / height) % 2.0
    parameter = combine_xyz((point["X"] - course * offset * width) / width, point["Y"] / height)
    fraction = vector_math("FRACTION", parameter)
    distances = vector_math("MINIMUM", fraction, (1.0, 1.0, 0.0) - fraction) * combine_xyz(width, height)
    return math("MULTIPLY_ADD", thickness, -0.5, math("MINIMUM", distances["X"], distances["Y"])), vector_math("FLOOR", parameter)


def grid(point: Expr, width: Input[float], height: Input[float], thickness: Input[float], offset: Input[float]) -> Bounded:
    """Lattice lines of a line thickness through the point's origin."""
    return Bounded.of(combine_xyz(lattice(point, width, height, offset, thickness)[0], thickness))


def coverage(distance: Input[float], width: Option[Input[float]], softness: Input[float], pixel: Input[float], growth: Input[float] = 0.0) -> Expr:
    """Builds grown distance-ramp coverage, width-capped when bounded."""
    span = math("ADD", softness, pixel)
    ramp = math("SUBTRACT", 0.5, math("SUBTRACT", distance, growth) / span, clamp=True)
    return width.map(lambda bound: math("MINIMUM", ramp, math("MULTIPLY_ADD", growth, 2.0, bound) / span)).default_value(ramp)


# --- [PROFILES]


def linear(local: Expr, length: Input[float], sweep: Input[float]) -> Expr:
    """Parameter across X over `length`, swept back into chevrons along Y by `sweep`."""
    return (local["X"] - abs(local["Y"]) * sweep) / length


def radial(local: Expr, radius: Input[float], aspect: Input[float]) -> Expr:
    """Parameter of elliptic rings reaching 1 at `radius`, horizontal radius `aspect` times the vertical."""
    return vector_math("LENGTH", local / combine_xyz(aspect, 1.0)) / radius


def angular(local: Expr) -> Expr:
    """Parameter of one counterclockwise turn from +X."""
    return math("ARCTAN2", local["Y"], local["X"]) / tau


def diamond(local: Expr, radius: Input[float]) -> Expr:
    """Parameter of square rings standing on a corner, reaching 1 at `radius`."""
    folded_pt = abs(local)
    return (folded_pt["X"] + folded_pt["Y"]) / radius


def rectangular(local: Expr, width: Input[float], height: Input[float]) -> Expr:
    """Parameter of rectangular rings reaching 1 at half extents `width` and `height`."""
    folded_pt = abs(local / combine_xyz(width, height))
    return math("MAXIMUM", folded_pt["X"], folded_pt["Y"])


def profiled(read: Callable[[Socket], Expr], cycles: tuple[Expr, *tuple[Expr, ...]]) -> tuple[Expr, ...]:
    """Periodic profiles in [0, 1] at cycle coordinates, one period per unit, through one Menu Switch over `PROFILE`."""
    steps = read(STEPS_SOCKET)
    items = {item.identifier: MenuItem(name=item.name, description=item.description) for item in WAVE_PROFILE.enum_items}
    waves = menu_switches(read(PROFILE_SOCKET), {items[profile]: tuple(periodic(profile, cycle, array_api) for cycle in cycles) for profile in get_args(WaveProfile.__value__)})
    return tuple(switch(steps, wave, math("MINIMUM", math("FLOOR", wave * (steps + 1.0)) / steps, 1.0)) for wave in waves)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "PROFILE",
    "Bounded",
    "Join",
    "angular",
    "box",
    "coverage",
    "cross",
    "diamond",
    "ellipse",
    "grid",
    "heart",
    "lattice",
    "line",
    "linear",
    "polygon",
    "profiled",
    "radial",
    "rectangular",
    "stroke",
    "triangle",
    "turned",
]
