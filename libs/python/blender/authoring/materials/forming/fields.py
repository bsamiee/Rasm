"""Quantities a process states, and what swells, varies, covers, fills, marks and cracks a face, in meters."""

from collections.abc import Iterable, Iterator
from functools import reduce
from itertools import accumulate
from math import e, pi, sqrt
from typing import Annotated, Final

import bpy
import msgspec

from rasm.nodes.expressions.textures import MapRange, Noise, Voronoi, WhiteNoise
from rasm.nodes.expressions.values import clamp, combine_xyz, Expr, Input, math, mix, positive, vector_math
from rasm.nodes.interfaces.controls import controls, replace_controls
from rasm.nodes.interfaces.sockets import Fixed
from rasm.records.fields import Identifier

# --- [VALUES] ---------------------------------------------------------------------------

LENGTHS: Final = frozenset({bpy.types.NodeSocketFloatDistance, bpy.types.NodeSocketVectorTranslation})
"""Sockets that hold a length, which Blender shows and reads in units of the scene."""


def usual(low: float, high: float, /) -> msgspec.Meta:
    """States the range a control usually takes, inside the limits its type sets."""
    return msgspec.Meta(extra={"usual": (low, high)})


# --- [TYPES] ----------------------------------------------------------------------------

# --- [QUANTITIES]

type Amount = Annotated[Input[float], msgspec.Meta(ge=0.0)]
type Angle = Annotated[Input[float], msgspec.Meta(ge=-pi, le=pi, extra={"unit": "rad"})]
type Direction = Annotated[Input, bpy.types.NodeSocketVectorDirection]
type Length = Annotated[Input[float], msgspec.Meta(ge=0.0, extra={"unit": "m"})]
type Offset = Annotated[Input[float], msgspec.Meta(extra={"unit": "m"})]
type Place = Annotated[Input, bpy.types.NodeSocketVectorTranslation]
type Share = Annotated[Input[float], msgspec.Meta(ge=0.0, le=1.0)]
type Signed = Annotated[Input[float], msgspec.Meta(ge=-1.0, le=1.0)]
type Stretch = Annotated[Input[float], msgspec.Meta(ge=0.05, le=20.0)]
type Temperature = Annotated[Input[float], msgspec.Meta(ge=0.0, extra={"unit": "K"})]
type Years = Annotated[Input[float], msgspec.Meta(ge=0.0, extra={"unit": "a"})]

# --- [UNEVENNESS]


class Relief(msgspec.Struct, frozen=True, kw_only=True):
    """Random rise and fall of a face, or stray of a line."""

    height: Annotated[Length, msgspec.Meta(description="Standard deviation from even")] = 0.0
    wavelength: Annotated[Length, msgspec.Meta(description="Longest distance between two rises")] = 0.01
    raggedness: Annotated[Share, msgspec.Meta(description="Height each halving of that distance keeps"), usual(0.2, 0.7)] = 0.55

    def at(self, place: Expr, seed: Input[float], /, *, octaves: float = 5.0) -> Expr:
        """Departure of a place in meters."""
        return ruggedness(place, self.wavelength, self.raggedness, seed=seed, octaves=octaves) * self.height


class Variation(msgspec.Struct, frozen=True, kw_only=True):
    """Random change of a tone, a gloss, a depth or a rate from place to place."""

    amount: Annotated[Amount, msgspec.Meta(description="Standard deviation of its logarithm, about the share it changes by"), usual(0.0, 1.0)] = 0.0
    wavelength: Annotated[Length, msgspec.Meta(description="Longest distance between two places alike")] = 0.03
    raggedness: Annotated[Share, msgspec.Meta(description="Change each halving of that distance keeps"), usual(0.4, 0.85)] = 0.6

    def at(self, place: Expr, seed: Input[float], /, *, octaves: float = 5.0) -> Expr:
        """Departure of a place, 0 on the mean."""
        return ruggedness(place, self.wavelength, self.raggedness, seed=seed, octaves=octaves) * self.amount

    def factor(self, place: Expr, seed: Input[float], /, *, octaves: float = 5.0) -> Expr:
        """What a place multiplies the mean by."""
        return math("EXPONENT", self.at(place, seed, octaves=octaves))


class Coverage(msgspec.Struct, frozen=True, kw_only=True):
    """Part of a face in patches with ragged borders."""

    share: Annotated[Share, msgspec.Meta(description="Share of the face it takes. A picture or a painted attribute linked here places it")] = 1.0
    size: Annotated[Length, msgspec.Meta(description="Longest distance between two patches")] = 0.3
    raggedness: Annotated[Share, msgspec.Meta(description="Departure each halving of the border keeps"), usual(0.4, 0.7)] = 0.55
    stretch: Annotated[Stretch, msgspec.Meta(description="Height of a patch over its width"), usual(0.3, 3.0)] = 1.0
    border: Annotated[Amount, msgspec.Meta(description="Width over which it thins out, a wash above 1"), usual(0.05, 3.0)] = 0.4

    def over(self, place: Expr, seed: Input[float], /, *, shift: Input[float] = 0.0) -> Expr:
        """Share of a place it covers, none at all where its own share is 0. A shift in standard deviations favors a place."""
        field = ruggedness(place / combine_xyz(1.0, self.stretch, 1.0), self.size, self.raggedness, seed=seed) + shift + deviate(self.share)
        return profile(field, (self.border * -0.5, self.border * 0.5)) * math("GREATER_THAN", self.share, 0.0)


# --- [BODIES]


class Body(msgspec.Struct, frozen=True, kw_only=True):
    """Grain, stone, bubble or spot nearest to a point: a number from 0 to 1 of its own, the way from its middle, mean radius and depth inside its outline in meters, negative outside it."""

    shade: Expr
    offset: Expr
    radius: Input[float]
    inside: Expr

    def draw(self, stream: float, /) -> Expr:
        """Three more uniform numbers of the body, apart for every stream."""
        return draws(combine_xyz(self.shade), stream)

    def cover(self, width: Input[float], /) -> Expr:
        """Share of a sample of a width in meters the body takes."""
        return profile(self.inside, (width * -0.5, width * 0.5))

    @property
    def dome(self) -> Expr:
        """Rise of a rounded body from its outline, 0, to its middle, 1."""
        rim = 1.0 - math("DIVIDE", self.inside, self.radius, clamp=True)
        return math("SQRT", positive(1.0 - rim * rim))


class Population(msgspec.Struct, frozen=True, kw_only=True):
    """Bodies strewn through stock in sizes that halve, each size taking an equal share."""

    size: Annotated[Length, msgspec.Meta(description="Diameter of the largest")] = 0.003
    share: Annotated[Share, msgspec.Meta(description="Area all of them take, up to about a tenth for each size"), usual(0.0, 0.3)] = 0.08
    raggedness: Annotated[Share, msgspec.Meta(description="Departure of an outline over the radius"), usual(0.0, 0.4)] = 0.2
    gathering: Annotated[Amount, msgspec.Meta(description="How far they crowd in some places and leave others clear, 0 for an even spread"), usual(0.0, 2.0)] = 0.0
    cluster: Annotated[Length, msgspec.Meta(description="Distance between crowded places"), usual(0.01, 1.0)] = 0.12
    halvings: Annotated[int, Fixed] = 2

    def strewn(self, place: Expr, seed: Input[float], /) -> Iterator[Body]:
        """Finds the bodies of a place.

        Yields:
            The nearest body of each size, coarsest first.
        """
        for index in range(self.halvings + 1):
            diameter, stream = self.size * 0.5**index, seed + 13.0 * index
            site = _strewn(place, diameter * 1.25, stream)
            radius = math("MINIMUM", diameter * 0.5 * mix(site.marks["Green"], 0.5, 1.0), site.reach)
            outline = ruggedness(place, diameter, seed=stream, octaves=2.0) * self.raggedness * radius
            crowded = math("EXPONENT", (ruggedness(site.place, self.cluster, seed=seed, octaves=2.0) - self.gathering * 0.5) * self.gathering)
            present = site.marks["Red"] < crowded * self.share * (10.0 / (self.halvings + 1))
            yield Body(shade=site.marks["Blue"], offset=site.offset, radius=radius, inside=mix(present, radius * -1.0, radius + outline - vector_math("LENGTH", site.offset)))

    def cover(self, place: Expr, seed: Input[float], width: Input[float], /) -> tuple[Expr, Expr, Expr]:
        """Joins the bodies of every size, the first size a point meets hiding the finer ones.

        Returns:
            Share of a sample of a width in meters they take, their rise in meters above their outlines, and the shade each keeps.
        """
        cover, rise, shade = stacked(((body.cover(width), body.dome * body.radius, body.shade) for body in self.strewn(place, seed)), (0.0, 0.5))
        return cover, rise, shade


class _Site(msgspec.Struct, frozen=True, kw_only=True):
    """Strewn place nearest to a point: its three draws, the way from it, half the way to the next one, and where it lies in stock."""

    marks: Expr
    offset: Expr
    reach: Expr
    place: Expr


# --- [GROWTH]


class Fronts(msgspec.Struct, frozen=True, kw_only=True):
    """Growth that starts at strewn places and spreads from them."""

    spacing: Annotated[Length, msgspec.Meta(description="Distance between the first places"), usual(0.005, 0.5)] = 0.12
    delay: Annotated[Years, msgspec.Meta(description="Mean wait before a place starts")] = 8.0
    speed: Annotated[Length, msgspec.Meta(description="Distance a front covers in a year"), usual(0.0002, 0.3)] = 0.0012
    variety: Annotated[Share, msgspec.Meta(description="Doublings and halvings of the speed between places")] = 1.0
    raggedness: Annotated[Share, msgspec.Meta(description="Departure of a front from a smooth outline")] = 0.6

    def since(self, place: Expr, age: Expr, rate: Expr, seed: Input[float], /) -> Expr:
        """Follows two generations, the second starting twice as densely and as much later, at a rate each place has of its own.

        Toward the border of its cell a place takes the mean pace, so two fronts meet without a seam.

        Returns:
            Years since the first of them passed a point, below 0 where it has yet to come.
        """

        def reached(index: int, /) -> Expr:
            pitch, stream = self.spacing * 0.5**index, seed + 13.0 * index
            site = _strewn(place, pitch, stream)
            distance = vector_math("LENGTH", site.offset)
            own = 1.0 - profile(distance / pitch, (0.25, 0.6))
            wait = mix(own, 1.0, site.marks["Red"] * 2.0) * (self.delay * (1.0 + index))
            pace = rate * self.speed * 0.5**index * math("POWER", 2.0, mix(own, 0.0, (site.marks["Green"] - 0.5) * 2.0) * self.variety)
            frayed = 1.0 + ruggedness(place, pitch, 0.6, seed=stream) * self.raggedness * 0.35
            return age - wait - distance * math("MAXIMUM", frayed, 0.05) / pace

        return math("MAXIMUM", reached(0), reached(1))


# --- [LINES]


class Strand(msgspec.Struct, frozen=True, kw_only=True):
    """Mark drawn along a line: its three draws, its pressure from 0 at its sides and ends to 1, and its section from side to side, -1 to 1."""

    marks: Expr
    pressure: Expr
    across: Expr


class Strokes(msgspec.Struct, frozen=True, kw_only=True):
    """Marks a wire, a die, a trowel or a grit drew along a face."""

    share: Annotated[Share, msgspec.Meta(description="Share of the face under them")] = 0.18
    length: Annotated[Length, msgspec.Meta(description="Length of the longest"), usual(0.005, 0.5)] = 0.035
    width: Annotated[Length, msgspec.Meta(description="Breadth of the widest"), usual(0.00002, 0.004)] = 0.0012
    depth: Annotated[Length, msgspec.Meta(description="Depth of the deepest"), usual(0.0, 0.001)] = 0.00025
    stray: Annotated[Length, msgspec.Meta(description="Distance one bends from its line")] = 0.002
    halvings: Annotated[int, Fixed] = 1

    def drawn(self, place: Expr, seed: Input[float], /) -> Iterator[Strand]:
        """Strews marks along X, each with its own place, length, breadth and pressure.

        Yields:
            The nearest mark of each breadth, widest first.
        """
        wandered = place + combine_xyz(y=ruggedness(place * (0.25, 1.0, 1.0), self.length, seed=seed, octaves=2.0) * self.stray)
        for index in range(self.halvings + 1):
            lane, stream = self.width * (3.0 * 0.5**index), seed + 13.0 * index
            row = math("FLOOR", wandered["Y"] / lane)
            shifted = wandered["X"] / (self.length * 1.5) + WhiteNoise().node(combine_xyz(row, stream))
            cell = math("FLOOR", shifted)
            marks = draws(combine_xyz(cell, row), stream)
            reach, breadth = mix(marks["Red"], 0.14, 0.46), mix(marks["Green"], 0.08, 0.17)
            along = (math("FRACT", shifted) - 0.5) / reach
            across = (math("FRACT", wandered["Y"] / lane) - mix(marks["Blue"], 0.2, 0.8)) / breadth
            present = draws(combine_xyz(cell, row), stream + 1.0)["Red"] < self.share * 3.0
            pressure = positive(1.0 - across * across) * positive(1.0 - along * along) * present
            yield Strand(marks=marks, pressure=pressure, across=clamp(across, -1.0, 1.0))


class Courses(msgspec.Struct, frozen=True, kw_only=True):
    """Lines a pitch apart, each departing from its place by its own draw."""

    pitch: Input[float]
    departure: Input[float]
    seed: Input[float]
    course: Input[float] = 0.0

    def edge(self, index: Expr, /) -> Expr:
        """Place in meters of the line that opens a course."""
        mark = WhiteNoise().node(combine_xyz(index + 0.5, self.course + 0.5, self.seed), socket="Value")
        return math("MULTIPLY_ADD", index, self.pitch, (2.0 * mark - 1.0) * self.departure)

    def at(self, coordinate: Expr, /) -> Expr:
        """Course a place lies in."""
        nearest = math("FLOOR", coordinate / self.pitch + 0.5)
        return nearest - (coordinate < self.edge(nearest))


class Crack(msgspec.Struct, frozen=True, kw_only=True):
    """Nearest crack of one generation: distance to its middle in meters, and whether it opened."""

    distance: Expr
    opened: Expr


class Fragment(msgspec.Struct, frozen=True, kw_only=True):
    """Piece a network of cracks leaves: its address and the box it fills in meters."""

    address: Expr
    low: Expr
    high: Expr


# --- [OPERATIONS] -----------------------------------------------------------------------


def inputs(record: msgspec.Struct, /) -> dict[Identifier, Input]:
    """Value or expression in every control of a record, by the key of its socket."""
    held = ((key, part.value) for key, part in controls(record))
    return {key: value if isinstance(value, Expr | float) else msgspec.convert(value, tuple[float, ...]) for key, value in held if isinstance(value, Expr | float | tuple)}


def in_meters[R: msgspec.Struct](record: R, meters_per_unit: Input[float], /) -> R:
    """The same record with the lengths its sockets hold taken from units of the scene to meters."""
    held = ((key, part.value) for key, part in controls(record) if part.socket is not None and part.socket.refined in LENGTHS)
    return replace_controls(record, {key: value * meters_per_unit for key, value in held if isinstance(value, Expr)})


# --- [NOISE]


def ruggedness(position: Expr, reach: Input[float], raggedness: Input[float] = 0.5, /, *, seed: Input[float] = 0.0, octaves: float = 5.0) -> Expr:
    """Departure of unit standard deviation from an even surface, each halving of the longest wavelength keeping a share of the last."""
    noise = Noise(normalize=False, detail=octaves, scale=1.0, roughness=raggedness).node(position / reach + _elsewhere(seed))
    return noise * math("SQRT", 1.0 - math("POWER", raggedness, 2.0)) * 3.6


def _elsewhere(seed: Input[float], /) -> Expr:
    """Shift that takes a seed to a part of a pattern no other seed reads."""
    return vector_math("SCALE", (sqrt(2.0), sqrt(3.0), sqrt(5.0)), seed)


def deviate(rank: Input[float], /) -> Expr:
    """Departure from the mean, in standard deviations, of the member of a normal population at a uniform rank."""
    held = clamp(rank, 2.0**-10, 1.0 - 2.0**-10)
    return math("LOGARITHM", held / (1.0 - held), e) * (sqrt(3.0) / pi)


def likened(rank: Expr, around: Expr, likeness: Input[float], /) -> Expr:
    """Uniform rank of a member drawn toward those near it, by a rugged field of the place they share."""
    apart = math("SQRT", 1.0 - math("POWER", likeness, 2.0))
    return 1.0 / (1.0 + math("EXPONENT", (around * likeness + deviate(rank) * apart) * -1.702))


def allotted[R: msgspec.Struct](rank: Expr, members: tuple[R, ...], /) -> tuple[R, Expr]:
    """Gives each member of a set the share of ranks from 0 to 1 its `weight` earns, and returns the one at a rank, every control of it read there, with its place in the set."""
    rows = tuple(map(inputs, members))
    ends = tuple(accumulate((row["weight"] for row in rows), lambda total, weight: total + weight, initial=math("ADD", 0.0, 0.0)))
    place = rank * ends[-1]
    reached = tuple(place > end for end in ends[1:-1])

    def read(values: Iterable[Input], /) -> Expr:
        first, *rest = values
        return reduce(lambda held, entry: mix(entry[0], held, entry[1]), zip(reached, rest, strict=True), mix(0.0, first, first))

    return replace_controls(members[0], {key: read(row[key] for row in rows) for key in rows[0]}), read(map(float, range(len(members))))


# --- [BODIES]


def _strewn(position: Expr, pitch: Input[float], seed: Input[float], /) -> _Site:
    """Finds the nearest of the places strewn a pitch apart."""
    shift = _elsewhere(seed)
    sample, cells = position / pitch + shift, Voronoi(scale=1.0, randomness=1.0)
    center = cells.node(sample, socket="Position", socket_type=bpy.types.NodeSocketVector)
    reach = msgspec.structs.replace(cells, feature="N_SPHERE_RADIUS").node(sample, socket="Radius")
    return _Site(marks=center.at("Color", bpy.types.NodeSocketColor), offset=(sample - center) * pitch, reach=reach * pitch, place=(center - shift) * pitch)


def packed(position: Expr, size: Input[float], volume: Input[float], /, *, film: Input[float], roundness: Input[float] = 0.5, halvings: int = 2, seed: Input[float] = 0.0) -> Iterator[Body]:
    """Packs bodies until only a film parts them, from the coarsest size down, each finer size filling the places the coarser ones left."""
    held = (1.0 - math("POWER", math("SUBTRACT", 1.0, volume, clamp=True), 1.0 / (halvings + 1))) * 1.25
    for index in range(halvings + 1):
        pitch, stream = size * 0.5**index, seed + 13.0 * index
        sample = position / pitch + _elsewhere(stream)
        cells = Voronoi(scale=1.0, randomness=0.9)
        center = cells.node(sample, socket="Position", socket_type=bpy.types.NodeSocketVector)
        marks, offset = center.at("Color", bpy.types.NodeSocketColor), sample - center
        wall = msgspec.structs.replace(cells, feature="DISTANCE_TO_EDGE").node(sample, socket="Distance") - film / pitch * 0.5
        rounded = mix(roundness, 1.1, 0.56) - vector_math("LENGTH", offset)
        yield Body(shade=marks["Red"], offset=offset * pitch, radius=pitch * 0.45, inside=mix(marks["Green"] < held, -1.0, math("SMOOTH_MIN", wall, rounded, 0.08)) * pitch)


def stacked(bodies: Iterable[tuple[Expr, ...]], ground: tuple[float, ...], /) -> tuple[Expr, ...]:
    """Joins the bodies a point meets, the first hiding the later ones: rows of a cover and what comes with it, over what the ground has in its place."""

    def under(held: tuple[Expr, ...], body: tuple[Expr, ...], /) -> tuple[Expr, ...]:
        taken = body[0] * (1.0 - held[0])
        return held[0] + taken, *(mix(taken, below, value) for below, value in zip(held[1:], body[1:], strict=True))

    none = math("ADD", 0.0, 0.0)
    return reduce(under, bodies, (none, *(none + value for value in ground)))


def draws(address: Expr, stream: Input[float], /) -> Expr:
    """Three uniform numbers of whatever an address names, apart for every stream."""
    return WhiteNoise(noise_dimensions="4D").node(address, stream, socket="Color", socket_type=bpy.types.NodeSocketColor)


# --- [CRACKS]


def cracked(
    point: Expr, along: Input[float], across: Input[float], /, *, divisions: int = 3, spread: Input[float] = 0.6, share: Input[float] = 1.0, seed: Input[float] = 0.0
) -> tuple[tuple[Crack, ...], Fragment]:
    """Divides a plane crack by crack, each new one meeting an older one at a right angle and ending there.

    Returns:
        Cracks from the oldest generation to the youngest, and the fragment they leave around the point.
    """
    departure = spread * 0.45
    rows = Courses(pitch=across, departure=across * departure, seed=seed)
    row = rows.at(point["Y"])
    ends = Courses(pitch=along, departure=along * departure, seed=seed + 1.0, course=row)
    shift = WhiteNoise().node(combine_xyz(row, seed, 3.0)) * along
    slot = ends.at(point["X"] - shift)
    low, high = combine_xyz(ends.edge(slot) + shift, rows.edge(row)), combine_xyz(ends.edge(slot + 1.0) + shift, rows.edge(row + 1.0))

    def between(before: Expr, after: Expr, line: Expr, other: Input[float], stream: float, /) -> Crack:
        """Nearer of the two lines a piece lies between, each line opened or not along its whole length."""
        marks = draws(combine_xyz(line + (before > after), other), seed + stream)
        return Crack(distance=math("MINIMUM", before, after), opened=marks["Green"] < share)

    before, after = point - low, high - point
    eldest = between(before["Y"], after["Y"], row, 0.0, 5.0), between(before["X"], after["X"], slot, row, 6.0)

    def divided(held: tuple[tuple[Crack, ...], Fragment], index: int, /) -> tuple[tuple[Crack, ...], Fragment]:
        cracks, piece = held
        marks = draws(piece.address, seed + (7.0 + index))
        extent = piece.high - piece.low
        upright = extent["X"] > extent["Y"]
        cut = piece.low + extent * mix(marks["Red"], 0.5 - spread * 0.35, math("MULTIPLY_ADD", spread, 0.35, 0.5))
        distance = mix(upright, point["Y"] - cut["Y"], point["X"] - cut["X"])
        beyond = distance > 0.0
        side = mix(upright, combine_xyz(y=1.0), combine_xyz(1.0))
        return (
            (*cracks, Crack(distance=abs(distance), opened=marks["Green"] < share)),
            Fragment(
                address=combine_xyz(piece.address["X"], piece.address["Y"], piece.address["Z"] * 2.0 + beyond), low=mix(side * beyond, piece.low, cut), high=mix(side * (1.0 - beyond), piece.high, cut)
            ),
        )

    whole = Fragment(address=combine_xyz(slot, row, 1.0), low=low, high=high)
    return reduce(divided, range(divisions), (eldest, whole))


# --- [PROFILES]


def profile(value: Input[float], transition: tuple[Input[float], Input[float]], /) -> Expr:
    """Remaps a range to zero to one with zero slope at either end, a range of no width being a step, where Map Range answers 0 on both sides."""
    lower, upper = transition
    return MapRange(interpolation_type="SMOOTHERSTEP", from_min=lower, from_max=math("MAXIMUM", upper, math("ADD", lower, 1e-6))).node(value)


def resolved(footprint_m: Input[float], pitch_m: Input[float], /) -> Expr:
    """Returns the remaining contrast of a feature at a sampling interval in the same units."""
    return 1.0 - profile(footprint_m, (pitch_m * 0.35, pitch_m))


def fading(distance: Input[float], reach: Input[float], /, *, power: float = 1.0) -> Expr:
    """What is left of 1 after a distance or a time, a third of it at the reach, all of it before the start and none past a reach of 0. A power above 1 holds on longer and then falls faster."""
    return math("EXPONENT", (positive(distance) / math("MAXIMUM", reach, 1e-9)) ** power * -1.0)


def notch(distance: Input[float], width: Input[float], /) -> Expr:
    """Depth of a V of a width at a distance from its middle, 1 there and 0 from its sides outward, and nothing at a width of 0."""
    return positive(1.0 - distance * 2.0 / math("MAXIMUM", width, 1e-9))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Amount",
    "Angle",
    "Courses",
    "Coverage",
    "Direction",
    "Fronts",
    "Length",
    "Offset",
    "Place",
    "Population",
    "Relief",
    "Share",
    "Signed",
    "Strokes",
    "Temperature",
    "Variation",
    "Years",
    "allotted",
    "cracked",
    "deviate",
    "fading",
    "packed",
    "profile",
    "ruggedness",
    "usual",
]
