"""Noise, strewn and packed bodies, strands, courses and cracks in meters."""

from collections.abc import Callable, Iterable, Iterator
from functools import reduce
from itertools import accumulate
from math import e, pi, sqrt

import bpy
import msgspec

from rasm.nodes.expressions.textures import MapRange, Noise, Voronoi, WhiteNoise
from rasm.nodes.expressions.values import clamp, combine_xyz, Expr, Input, math, mix, positive, vector_math

# --- [TYPES] ----------------------------------------------------------------------------


class Body(msgspec.Struct, frozen=True, kw_only=True):
    """Grain, stone, bubble or spot nearest to a point: a number from 0 to 1 of its own, the way from its middle, mean radius and depth inside its outline in meters, negative outside it."""

    shade: Expr
    offset: Expr
    radius: Expr
    inside: Expr

    def draw(self, stream: float, /) -> Expr:
        """Three more uniform numbers of the body, apart for every stream."""
        return draws(combine_xyz(self.shade), stream)

    def cover(self, width: Input[float], /) -> Expr:
        """Share of a sample of a width in meters the body takes."""
        return profile(self.inside, (math("MULTIPLY", width, -0.5), math("MULTIPLY", width, 0.5)))

    @property
    def dome(self) -> Expr:
        """Rise of a rounded body from its outline, 0, to its middle, 1."""
        rim = 1.0 - math("DIVIDE", self.inside, self.radius, clamp=True)
        return math("SQRT", positive(1.0 - rim * rim))


class _Site(msgspec.Struct, frozen=True, kw_only=True):
    """Strewn place nearest to a point: its three draws, the way from it, half the way to the next one, and where it lies in stock."""

    marks: Expr
    offset: Expr
    reach: Expr
    place: Expr


class Strand(msgspec.Struct, frozen=True, kw_only=True):
    """Mark drawn along a line: its three draws, its pressure from 0 at its sides and ends to 1, and its section from side to side, -1 to 1."""

    marks: Expr
    pressure: Expr
    across: Expr


class Courses(msgspec.Struct, frozen=True, kw_only=True):
    """Lines a pitch apart, each departing from its place by its own draw."""

    pitch: Expr
    departure: Input[float]
    seed: Input[float]
    course: Input[float] = 0.0

    def edge(self, index: Expr, /) -> Expr:
        """Place in meters of the line that opens a course."""
        mark = WhiteNoise().node(combine_xyz(index + 0.5, math("ADD", self.course, 0.5), self.seed), socket="Value")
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

# --- [NOISE]


def ruggedness(position: Expr, reach: Input[float], raggedness: Input[float] = 0.5, /, *, seed: Input[float] = 0.0, octaves: float = 5.0) -> Expr:
    """Departure of unit standard deviation from an even surface, each halving of the longest wavelength keeping a share of the last."""
    shift = vector_math("SCALE", (sqrt(2.0), sqrt(3.0), sqrt(5.0)), seed)
    noise = Noise(normalize=False, detail=octaves, scale=1.0, roughness=raggedness).node(position / reach + shift)
    return noise * math("SQRT", math("SUBTRACT", 1.0, math("POWER", raggedness, 2.0))) * 3.6


def patches(field: Expr, share: Input[float], /, border: Input[float] = 0.2) -> Expr:
    """Part of a rugged field that covers a share of the area, its border a width in standard deviations."""
    return profile(field + deviate(share), (math("MULTIPLY", border, -0.5), math("MULTIPLY", border, 0.5)))


def deviate(rank: Input[float], /) -> Expr:
    """Departure from the mean, in standard deviations, of the member of a normal population at a uniform rank."""
    held = clamp(rank, 2.0**-10, 1.0 - 2.0**-10)
    return math("LOGARITHM", held / (1.0 - held), e) * (sqrt(3.0) / pi)


def tone(rank: Input[float], spread: Input[float], /) -> Expr:
    """Factor by which a member departs from a median, its logarithm normal with a spread."""
    return math("EXPONENT", deviate(rank) * spread)


def allotted(rank: Expr, weights: Iterable[Input[float]], /) -> Callable[[Iterable[Input]], Expr]:
    """Gives each member of a set the share of ranks from 0 to 1 its weight earns, and returns what reads a value of the member at the rank."""
    ends = tuple(accumulate(weights, lambda total, weight: math("ADD", total, weight), initial=math("ADD", 0.0, 0.0)))
    place = rank * ends[-1]
    reached = tuple(place > end for end in ends[1:-1])

    def read(values: Iterable[Input], /) -> Expr:
        first, *rest = values
        return reduce(lambda held, entry: mix(entry[0], held, entry[1]), zip(reached, rest, strict=True), mix(0.0, first, first))

    return read


# --- [BODIES]


def _strewn(position: Expr, pitch: Input[float], seed: Input[float], /) -> _Site:
    """Finds the nearest of the places strewn a pitch apart."""
    shift = vector_math("SCALE", (sqrt(2.0), sqrt(3.0), sqrt(5.0)), seed)
    sample, cells = position / pitch + shift, Voronoi(scale=1.0, randomness=1.0)
    center = cells.node(sample, socket="Position", socket_type=bpy.types.NodeSocketVector)
    reach = msgspec.structs.replace(cells, feature="N_SPHERE_RADIUS").node(sample, socket="Radius")
    return _Site(marks=center.at("Color", bpy.types.NodeSocketColor), offset=(sample - center) * pitch, reach=reach * pitch, place=(center - shift) * pitch)


def bodies(
    position: Expr,
    size: Input[float],
    share: Input[float],
    /,
    *,
    raggedness: Input[float] = 0.2,
    halvings: int = 2,
    gathering: Input[float] = 0.0,
    cluster: Input[float] = 0.1,
    seed: Input[float] = 0.0,
) -> Iterator[Body]:
    """Strews bodies through stock in sizes that halve, each size taking an equal share of a cut face, up to about a tenth of it.

    Gathering is the standard deviation of the logarithm of that share between places a cluster apart.

    Yields:
        The nearest body of each size, coarsest first.
    """
    for index in range(halvings + 1):
        diameter, stream = math("MULTIPLY", size, 0.5**index), math("ADD", seed, 13.0 * index)
        site = _strewn(position, diameter * 1.25, stream)
        radius = math("MINIMUM", diameter * 0.5 * mix(site.marks["Green"], 0.5, 1.0), site.reach)
        outline = ruggedness(position, diameter, seed=stream, octaves=2.0) * raggedness * radius
        crowded = math("EXPONENT", (ruggedness(site.place, cluster, seed=seed, octaves=2.0) - math("MULTIPLY", gathering, 0.5)) * gathering)
        present = site.marks["Red"] < crowded * share * (10.0 / (halvings + 1))
        yield Body(shade=site.marks["Blue"], offset=site.offset, radius=radius, inside=mix(present, radius * -1.0, radius + outline - vector_math("LENGTH", site.offset)))


def packed(position: Expr, size: Input[float], volume: Input[float], /, *, film: Input[float], roundness: Input[float] = 0.5, halvings: int = 2, seed: Input[float] = 0.0) -> Iterator[Body]:
    """Packs bodies until only a film parts them, from the coarsest size down, each finer size filling the places the coarser ones left."""
    held = (1.0 - math("POWER", math("SUBTRACT", 1.0, volume, clamp=True), 1.0 / (halvings + 1))) * 1.25
    for index in range(halvings + 1):
        pitch, stream = math("MULTIPLY", size, 0.5**index), math("ADD", seed, 13.0 * index)
        sample = position / pitch + vector_math("SCALE", (sqrt(2.0), sqrt(3.0), sqrt(5.0)), stream)
        cells = Voronoi(scale=1.0, randomness=0.9)
        center = cells.node(sample, socket="Position", socket_type=bpy.types.NodeSocketVector)
        marks, offset = center.at("Color", bpy.types.NodeSocketColor), sample - center
        wall = msgspec.structs.replace(cells, feature="DISTANCE_TO_EDGE").node(sample, socket="Distance") - math("DIVIDE", film, pitch) * 0.5
        rounded = mix(roundness, 1.1, 0.56) - vector_math("LENGTH", offset)
        yield Body(shade=marks["Red"], offset=offset * pitch, radius=pitch * 0.45, inside=mix(marks["Green"] < held, -1.0, math("SMOOTH_MIN", wall, rounded, 0.08)) * pitch)


def gathered(held: Iterable[Body], width: Input[float], /) -> tuple[Expr, Expr, Expr]:
    """Joins bodies of several sizes, the first size a point meets hiding the finer ones.

    Returns:
        Share of a sample the bodies take, their rise in meters above their outlines, and the shade each keeps.
    """

    def under(state: tuple[Expr, Expr, Expr], body: Body, /) -> tuple[Expr, Expr, Expr]:
        cover, rise, mark = state
        taken = body.cover(width) * (1.0 - cover)
        return cover + taken, rise + taken * body.dome * body.radius, mix(taken, mark, body.shade)

    none = math("ADD", 0.0, 0.0)
    return reduce(under, held, (none, none, none + 0.5))


def draws(address: Expr, stream: Input[float], /) -> Expr:
    """Three uniform numbers of whatever an address names, apart for every stream."""
    return WhiteNoise(noise_dimensions="4D").node(address, stream, socket="Color", socket_type=bpy.types.NodeSocketColor)


# --- [GROWTH]


def spread_since(
    position: Expr,
    age: Expr,
    /,
    *,
    spacing: Input[float],
    speed: Expr,
    delay: Input[float],
    variety: Input[float] = 1.0,
    raggedness: Input[float] = 0.5,
    generations: int = 2,
    seed: Input[float] = 0.0,
) -> Expr:
    """Years since growth that starts at strewn places and spreads from them reached a point, below 0 where it has yet to come.

    Each generation starts twice as densely and as much later. Toward the border of its cell a place
    takes the mean pace, so two fronts meet without a seam.

    Returns:
        Years since the first of the generations passed.
    """

    def reached(index: int, /) -> Expr:
        pitch, stream = math("MULTIPLY", spacing, 0.5**index), math("ADD", seed, 13.0 * index)
        site = _strewn(position, pitch, stream)
        distance = vector_math("LENGTH", site.offset)
        own = 1.0 - profile(distance / pitch, (0.25, 0.6))
        wait = mix(own, 1.0, site.marks["Red"] * 2.0) * math("MULTIPLY", delay, 1.0 + index)
        pace = speed * 0.5**index * math("POWER", 2.0, mix(own, 0.0, (site.marks["Green"] - 0.5) * 2.0) * variety)
        frayed = 1.0 + ruggedness(position, pitch, 0.6, seed=stream) * raggedness * 0.35
        return age - wait - distance * math("MAXIMUM", frayed, 0.05) / pace

    return reduce(lambda first, later: math("MAXIMUM", first, later), map(reached, range(generations)))


# --- [LINES]


def strands(position: Expr, length: Input[float], width: Input[float], share: Input[float], /, *, stray: Input[float] = 0.0, halvings: int = 1, seed: Input[float] = 0.0) -> Iterator[Strand]:
    """Strews marks along X, each with its own place, length, breadth and pressure, in breadths that halve."""
    wandered = position + combine_xyz(y=ruggedness(position * (0.25, 1.0, 1.0), length, seed=seed, octaves=2.0) * stray)
    for index in range(halvings + 1):
        lane, stream = math("MULTIPLY", width, 3.0 * 0.5**index), math("ADD", seed, 13.0 * index)
        row = math("FLOOR", wandered["Y"] / lane)
        shifted = wandered["X"] / math("MULTIPLY", length, 1.5) + WhiteNoise().node(combine_xyz(row, stream))
        cell = math("FLOOR", shifted)
        marks = draws(combine_xyz(cell, row), stream)
        reach, breadth = mix(marks["Red"], 0.14, 0.46), mix(marks["Green"], 0.08, 0.17)
        along = (math("FRACT", shifted) - 0.5) / reach
        across = (math("FRACT", wandered["Y"] / lane) - mix(marks["Blue"], 0.2, 0.8)) / breadth
        present = draws(combine_xyz(cell, row), stream + 1.0)["Red"] < math("MULTIPLY", share, 3.0)
        pressure = positive(1.0 - across * across) * positive(1.0 - along * along) * present
        yield Strand(marks=marks, pressure=pressure, across=clamp(across, -1.0, 1.0))


def cracked(
    point: Expr, along: Input[float], across: Input[float], /, *, divisions: int = 3, spread: Input[float] = 0.6, share: Input[float] = 1.0, seed: Input[float] = 0.0
) -> tuple[tuple[Crack, ...], Fragment]:
    """Divides a plane crack by crack, each new one meeting an older one at a right angle and ending there.

    Returns:
        Cracks from the oldest generation to the youngest, and the fragment they leave around the point.
    """
    departure = math("MULTIPLY", spread, 0.45)
    rows = Courses(pitch=math("ADD", across, 0.0), departure=math("MULTIPLY", across, departure), seed=seed)
    row = rows.at(point["Y"])
    ends = Courses(pitch=math("ADD", along, 0.0), departure=math("MULTIPLY", along, departure), seed=math("ADD", seed, 1.0), course=row)
    shift = WhiteNoise().node(combine_xyz(row, seed, 3.0)) * along
    slot = ends.at(point["X"] - shift)
    low, high = combine_xyz(ends.edge(slot) + shift, rows.edge(row)), combine_xyz(ends.edge(slot + 1.0) + shift, rows.edge(row + 1.0))

    def between(before: Expr, after: Expr, line: Expr, other: Input[float], stream: float, /) -> Crack:
        """Nearer of the two lines a piece lies between, each line opened or not along its whole length."""
        marks = draws(combine_xyz(line + (before > after), other), math("ADD", seed, stream))
        return Crack(distance=math("MINIMUM", before, after), opened=marks["Green"] < share)

    before, after = point - low, high - point
    eldest = between(before["Y"], after["Y"], row, 0.0, 5.0), between(before["X"], after["X"], slot, row, 6.0)

    def divided(held: tuple[tuple[Crack, ...], Fragment], index: int, /) -> tuple[tuple[Crack, ...], Fragment]:
        cracks, piece = held
        marks = draws(piece.address, math("ADD", seed, 7.0 + index))
        extent = piece.high - piece.low
        upright = extent["X"] > extent["Y"]
        cut = piece.low + extent * mix(marks["Red"], math("SUBTRACT", 0.5, math("MULTIPLY", spread, 0.35)), math("MULTIPLY_ADD", spread, 0.35, 0.5))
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
    """Remaps a range to zero to one with zero slope at either end."""
    lower, upper = transition
    return MapRange(interpolation_type="SMOOTHERSTEP", from_min=lower, from_max=upper).node(value)


def resolved(footprint_m: Input[float], pitch_m: Input[float], /) -> Expr:
    """Returns the remaining contrast of a feature at a sampling interval in the same units."""
    return 1.0 - profile(footprint_m, (math("MULTIPLY", pitch_m, 0.35), pitch_m))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Body", "Courses", "allotted", "bodies", "cracked", "deviate", "gathered", "packed", "patches", "profile", "resolved", "ruggedness", "spread_since", "strands", "tone"]
