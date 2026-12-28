"""Noise, strewn and packed bodies, strands, courses and cracks in meters."""

from collections.abc import Iterable, Iterator
from functools import reduce
from itertools import product, starmap
from math import e, pi, sqrt, tau
from typing import overload

import bpy
import msgspec

from rasm.nodes.expressions.terms import clamped, Expr, math, mixed, positive, Scalar, Term, vector, xyz
from rasm.nodes.expressions.textures import MapRange, Noise, Voronoi, WhiteNoise

# --- [TYPES] ----------------------------------------------------------------------------


class PeriodicChart(msgspec.Struct, frozen=True, kw_only=True):
    """A repeating metric rectangle with bedding along an integer UV winding."""

    uv: Expr
    width_m: float
    height_m: float
    winding: tuple[int, int] = (0, 1)


class MarkedSite(msgspec.Struct, frozen=True, kw_only=True):
    """Nearest feature with independent marks and a conservative isolated support."""

    position: Expr | PeriodicChart
    distance: Expr
    distance_m: Expr
    offset_m: Expr
    support: Expr
    support_m: Expr
    address: Expr
    marks: Expr


class Body(msgspec.Struct, frozen=True, kw_only=True):
    """Grain, stone, bubble or spot nearest to a point: its three draws, mean radius and depth inside its outline in meters, negative outside it."""

    marks: Expr
    offset: Expr
    radius: Expr
    inside: Expr

    def cover(self, width: Scalar, /) -> Expr:
        """Share of a sample of a width in meters the body takes."""
        return profile(self.inside, (math("MULTIPLY", width, -0.5), math("MULTIPLY", width, 0.5)))

    @property
    def dome(self) -> Expr:
        """Rise of a rounded body from its outline, 0, to its middle, 1."""
        rim = 1.0 - math("DIVIDE", self.inside, self.radius, clamp=True)
        return math("SQRT", positive(1.0 - rim * rim))


class Strand(msgspec.Struct, frozen=True, kw_only=True):
    """Mark drawn along a line: its three draws, its pressure from 0 at its sides and ends to 1, and its section from side to side, -1 to 1."""

    marks: Expr
    pressure: Expr
    across: Expr


class Courses(msgspec.Struct, frozen=True, kw_only=True):
    """Lines a pitch apart, each departing from its place by its own draw."""

    pitch: Expr
    departure: Scalar
    seed: Scalar
    course: Scalar = 0.0

    def edge(self, index: Expr, /) -> Expr:
        """Place in meters of the line that opens a course."""
        mark = WhiteNoise().node(xyz(index + 0.5, math("ADD", self.course, 0.5), self.seed), socket="Value")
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


def periodic_coordinates(uv: Expr, width_m: Scalar, height_m: Scalar, /) -> tuple[Expr, Expr]:
    """Embeds a metric chart in the four coordinates of a torus."""

    def circle(turns: Expr, circumference: Scalar, /) -> tuple[Expr, Expr]:
        angle = math("FRACT", turns) * tau
        radius = math("DIVIDE", circumference, tau)
        return radius * math("COSINE", angle), radius * math("SINE", angle)

    x, y = circle(uv["X"], width_m)
    z, w = circle(uv["Y"], height_m)
    return xyz(x, y, z), w


def metric_noise(position_m: Expr | PeriodicChart, pitch_m: Scalar, /, *, seed: Scalar = 0.0, detail: float = 1.0) -> Expr:
    """Samples metric fractal noise with an independently translated position stream."""
    shift = vector("SCALE", (sqrt(2.0), sqrt(3.0), sqrt(5.0)), seed)
    match position_m:
        case PeriodicChart(uv=uv, width_m=width, height_m=height):
            point, w = periodic_coordinates(uv, width, height)
            return Noise(noise_dimensions="4D", detail=detail, scale=1.0).node(point / pitch_m + shift, w / pitch_m)
        case Expr():
            return Noise(detail=detail, scale=1.0).node(position_m / pitch_m + shift)


def ruggedness(position: Expr, reach: Scalar, raggedness: Scalar = 0.5, /, *, seed: Scalar = 0.0, octaves: float = 5.0) -> Expr:
    """Departure of unit standard deviation from an even surface, each halving of the longest wavelength keeping a share of the last."""
    shift = vector("SCALE", (sqrt(2.0), sqrt(3.0), sqrt(5.0)), seed)
    noise = Noise(normalize=False, detail=octaves, scale=1.0, roughness=raggedness).node(position / reach + shift)
    return noise * math("SQRT", math("SUBTRACT", 1.0, math("POWER", raggedness, 2.0))) * 3.6


def patches(field: Expr, share: Scalar, /, border: Scalar = 0.2) -> Expr:
    """Part of a rugged field that covers a share of the area, its border a width in standard deviations."""
    return profile(field + deviate(share), (math("MULTIPLY", border, -0.5), math("MULTIPLY", border, 0.5)))


def deviate(rank: Scalar, /) -> Expr:
    """Departure from the mean, in standard deviations, of the member of a normal population at a uniform rank."""
    held = clamped(rank, 2.0**-10, 1.0 - 2.0**-10)
    return math("LOGARITHM", held / (1.0 - held), e) * (sqrt(3.0) / pi)


def tone(rank: Scalar, spread: Scalar, /) -> Expr:
    """Factor by which a member departs from a median, its logarithm normal with a spread."""
    return math("EXPONENT", deviate(rank) * spread)


# --- [BODIES]


def marked_sites(position_m: Expr | PeriodicChart, pitch_m: tuple[float, float, float] | Expr, /, *, seed: Scalar = 0.0, jitter: Scalar = 0.54, distortion: Term | None = None) -> MarkedSite:
    """Samples a site, its stable cell address and an isolated support.

    The solid support is the insphere in the pitch-normalized domain. On a
    repeating chart, X and Z pitches determine the integer repeat counts and
    support is a conservative bound. Distortion is applied in stock meters.

    Returns:
        The nearest seed, cell marks and inscribed radius in normalized and metric coordinates.
    """
    shift = vector("SCALE", (sqrt(2.0), sqrt(3.0), sqrt(5.0)), seed)
    randomness = math("MULTIPLY", jitter, 1.0, clamp=True)
    displacement = distortion or (0.0, 0.0, 0.0)
    pitch = pitch_m if isinstance(pitch_m, Expr) else xyz(*pitch_m)

    site_m: Expr | PeriodicChart
    match position_m:
        case PeriodicChart(uv=uv, width_m=width, height_m=height):
            columns, rows = (math("MAXIMUM", math("ROUND", circumference / cell_pitch), 1.0) for circumference, cell_pitch in ((width, pitch["X"]), (height, pitch["Z"])))
            counts = xyz(columns, rows, 1.0)
            sample = uv + vector("DIVIDE", displacement, (width, height, 1.0))
            at = xyz(math("FRACT", sample["X"]) * columns, math("FRACT", sample["Y"]) * rows)
            cell = vector("FLOOR", at)
            local = at - cell

            def address(index: Expr, /) -> Expr:
                return xyz(index["X"] % columns, index["Y"] % rows, seed)

            def candidate(i: int, j: int, /) -> tuple[Expr, Expr]:
                delta = (float(i), float(j), 0.0)
                jitter_marks = WhiteNoise().node(address(cell + delta), socket="Color", socket_type=bpy.types.NodeSocketColor)
                center = xyz(mixed(randomness, 0.5, jitter_marks["Red"]), mixed(randomness, 0.5, jitter_marks["Green"])) + delta
                offset = local - center
                return vector("DOT_PRODUCT", offset, offset), center

            def nearer(a: tuple[Expr, Expr], b: tuple[Expr, Expr], /) -> tuple[Expr, Expr]:
                return math("MINIMUM", a[0], b[0]), mixed(b[0] < a[0], a[1], b[1])

            neighbors = ((i, j) for i, j in product(range(-2, 3), repeat=2) if abs(i) + abs(j) < 4)
            squared, center = reduce(nearer, starmap(candidate, neighbors))
            scale = vector("DIVIDE", (width, height, 1.0), counts)
            site_m = msgspec.structs.replace(position_m, uv=(cell + center) / counts)
            offset = (local - center) * scale
            distance = math("SQRT", squared)
            border = math("MAXIMUM", abs(math("FRACT", center["X"]) - 0.5), abs(math("FRACT", center["Y"]) - 0.5))
            support = (1.0 - 0.5 * randomness - border) * 0.5
            minimum_pitch = math("MINIMUM", scale["X"], scale["Y"])
            cell_id, stream = address(cell + vector("FLOOR", center)), 1.0
        case Expr():
            sample = (position_m + displacement) / pitch + shift
            cells = Voronoi(scale=1.0, randomness=randomness)
            distance = cells.node(sample, socket="Distance")
            center = distance.at("Position", bpy.types.NodeSocketVector)
            site_m = (center - shift) * pitch
            offset = (sample - center) * pitch
            minimum_pitch = math("MINIMUM", pitch["X"], math("MINIMUM", pitch["Y"], pitch["Z"]))
            support = msgspec.structs.replace(cells, feature="N_SPHERE_RADIUS").node(sample, socket="Radius")
            cell_id, stream = vector("FLOOR", center), math("ADD", seed, 1.0)
    return MarkedSite(
        position=site_m,
        distance=distance,
        distance_m=vector("LENGTH", offset),
        offset_m=offset,
        support=support,
        support_m=support * minimum_pitch,
        address=cell_id,
        marks=WhiteNoise(noise_dimensions="4D").node(cell_id, stream, socket="Color", socket_type=bpy.types.NodeSocketColor),
    )


def bodies(position: Expr, size: Scalar, share: Scalar, /, *, raggedness: Scalar = 0.2, halvings: int = 2, seed: Scalar = 0.0) -> Iterator[Body]:
    """Strews bodies through stock in sizes that halve, each size taking an equal share of a cut face, up to about a tenth of it."""
    for index in range(halvings + 1):
        diameter, stream = math("MULTIPLY", size, 0.5**index), math("ADD", seed, 13.0 * index)
        pitch = diameter * 1.25
        site = marked_sites(position, xyz(pitch, pitch, pitch), seed=stream, jitter=1.0)
        radius = math("MINIMUM", diameter * 0.5 * mixed(site.marks["Green"], 0.5, 1.0), site.support_m)
        outline = ruggedness(position, diameter, seed=stream, octaves=2.0) * raggedness * radius
        present = site.marks["Red"] < math("MULTIPLY", share, 10.0 / (halvings + 1))
        yield Body(marks=_redrawn(site.address, stream), offset=site.offset_m, radius=radius, inside=mixed(present, radius * -1.0, radius + outline - site.distance_m))


def packed(position: Expr, size: Scalar, volume: Scalar, /, *, film: Scalar, roundness: Scalar = 0.5, halvings: int = 2, seed: Scalar = 0.0) -> Iterator[Body]:
    """Packs bodies until only a film parts them, from the coarsest size down, each finer size filling the places the coarser ones left."""
    held = (1.0 - math("POWER", math("SUBTRACT", 1.0, volume, clamp=True), 1.0 / (halvings + 1))) * 1.25
    for index in range(halvings + 1):
        pitch, stream = math("MULTIPLY", size, 0.5**index), math("ADD", seed, 13.0 * index)
        sample = position / pitch + vector("SCALE", (sqrt(2.0), sqrt(3.0), sqrt(5.0)), stream)
        cells = Voronoi(scale=1.0, randomness=0.9)
        center = cells.node(sample, socket="Position", socket_type=bpy.types.NodeSocketVector)
        marks, offset = _redrawn(vector("FLOOR", center), stream), sample - center
        wall = msgspec.structs.replace(cells, feature="DISTANCE_TO_EDGE").node(sample, socket="Distance") - math("DIVIDE", film, pitch) * 0.5
        rounded = mixed(roundness, 1.1, 0.56) - vector("LENGTH", offset)
        present = _redrawn(vector("FLOOR", center), stream + 1.0)["Red"] < held
        yield Body(marks=marks, offset=offset * pitch, radius=pitch * 0.45, inside=mixed(present, -1.0, math("SMOOTH_MIN", wall, rounded, 0.08)) * pitch)


def gathered(strewn: Iterable[Body], width: Scalar, /) -> tuple[Expr, Expr, Expr]:
    """Joins bodies of several sizes, the first size a point meets hiding the finer ones.

    Returns:
        Share of a sample the bodies take, their rise in meters above their outlines, and a draw each keeps.
    """

    def under(held: tuple[Expr, Expr, Expr], body: Body, /) -> tuple[Expr, Expr, Expr]:
        cover, rise, mark = held
        taken = body.cover(width) * (1.0 - cover)
        return cover + taken, rise + taken * body.dome * body.radius, mixed(taken, mark, body.marks["Red"])

    none = math("ADD", 0.0, 0.0)
    return reduce(under, strewn, (none, none, none + 0.5))


def _redrawn(address: Expr, stream: Scalar, /) -> Expr:
    return WhiteNoise(noise_dimensions="4D").node(address, stream, socket="Color", socket_type=bpy.types.NodeSocketColor)


# --- [GROWTH]


def spread_since(position: Expr, age: Expr, /, *, spacing: Scalar, speed: Expr, delay: Scalar, variety: Scalar = 1.0, raggedness: Scalar = 0.5, generations: int = 2, seed: Scalar = 0.0) -> Expr:
    """Years since growth that starts at strewn places and spreads from them reached a point, below 0 where it has yet to come.

    Each generation starts twice as densely and as much later. Toward the border of its cell a place
    takes the mean pace, so two fronts meet without a seam.

    Returns:
        Years since the first of the generations passed.
    """

    def reached(index: int, /) -> Expr:
        pitch, stream = math("MULTIPLY", spacing, 0.5**index), math("ADD", seed, 13.0 * index)
        site = marked_sites(position, xyz(pitch, pitch, pitch), seed=stream, jitter=1.0)
        own = 1.0 - profile(site.distance_m / pitch, (0.25, 0.6))
        wait = mixed(own, 1.0, site.marks["Red"] * 2.0) * math("MULTIPLY", delay, 1.0 + index)
        pace = speed * 0.5**index * math("POWER", 2.0, mixed(own, 0.0, (site.marks["Green"] - 0.5) * 2.0) * variety)
        frayed = 1.0 + ruggedness(position, pitch, 0.6, seed=stream) * raggedness * 0.35
        return age - wait - site.distance_m * math("MAXIMUM", frayed, 0.05) / pace

    return reduce(lambda first, later: math("MAXIMUM", first, later), map(reached, range(generations)))


# --- [LINES]


def strands(position: Expr, length: Scalar, width: Scalar, share: Scalar, /, *, stray: Scalar = 0.0, halvings: int = 1, seed: Scalar = 0.0) -> Iterator[Strand]:
    """Strews marks along X, each with its own place, length, breadth and pressure, in breadths that halve."""
    wandered = position + xyz(y=ruggedness(position * (0.25, 1.0, 1.0), length, seed=seed, octaves=2.0) * stray)
    for index in range(halvings + 1):
        lane, stream = math("MULTIPLY", width, 3.0 * 0.5**index), math("ADD", seed, 13.0 * index)
        row = math("FLOOR", wandered["Y"] / lane)
        shifted = wandered["X"] / math("MULTIPLY", length, 1.5) + WhiteNoise().node(xyz(row, stream))
        cell = math("FLOOR", shifted)
        marks = _redrawn(xyz(cell, row), stream)
        reach, breadth = mixed(marks["Red"], 0.14, 0.46), mixed(marks["Green"], 0.08, 0.17)
        along = (math("FRACT", shifted) - 0.5) / reach
        across = (math("FRACT", wandered["Y"] / lane) - mixed(marks["Blue"], 0.2, 0.8)) / breadth
        present = _redrawn(xyz(cell, row), stream + 1.0)["Red"] < math("MULTIPLY", share, 3.0)
        pressure = positive(1.0 - across * across) * positive(1.0 - along * along) * present
        yield Strand(marks=marks, pressure=pressure, across=clamped(across, -1.0, 1.0))


def cracked(point: Expr, along: Scalar, across: Scalar, /, *, divisions: int = 3, spread: Scalar = 0.6, share: Scalar = 1.0, seed: Scalar = 0.0) -> tuple[tuple[Crack, ...], Fragment]:
    """Divides a plane crack by crack, each new one meeting an older one at a right angle and ending there.

    Returns:
        Cracks from the oldest generation to the youngest, and the fragment they leave around the point.
    """
    departure = math("MULTIPLY", spread, 0.45)
    rows = Courses(pitch=math("ADD", across, 0.0), departure=math("MULTIPLY", across, departure), seed=seed)
    row = rows.at(point["Y"])
    ends = Courses(pitch=math("ADD", along, 0.0), departure=math("MULTIPLY", along, departure), seed=math("ADD", seed, 1.0), course=row)
    shift = WhiteNoise().node(xyz(row, seed, 3.0)) * along
    slot = ends.at(point["X"] - shift)
    low, high = xyz(ends.edge(slot) + shift, rows.edge(row)), xyz(ends.edge(slot + 1.0) + shift, rows.edge(row + 1.0))

    def between(before: Expr, after: Expr, line: Expr, other: Scalar, stream: float, /) -> Crack:
        """Nearer of the two lines a piece lies between, each line opened or not along its whole length."""
        marks = _redrawn(xyz(line + (before > after), other), math("ADD", seed, stream))
        return Crack(distance=math("MINIMUM", before, after), opened=marks["Green"] < share)

    before, after = point - low, high - point
    eldest = between(before["Y"], after["Y"], row, 0.0, 5.0), between(before["X"], after["X"], slot, row, 6.0)

    def divided(held: tuple[tuple[Crack, ...], Fragment], index: int, /) -> tuple[tuple[Crack, ...], Fragment]:
        cracks, piece = held
        marks = _redrawn(piece.address, math("ADD", seed, 7.0 + index))
        extent = piece.high - piece.low
        upright = extent["X"] > extent["Y"]
        cut = piece.low + extent * mixed(marks["Red"], math("SUBTRACT", 0.5, math("MULTIPLY", spread, 0.35)), math("MULTIPLY_ADD", spread, 0.35, 0.5))
        distance = mixed(upright, point["Y"] - cut["Y"], point["X"] - cut["X"])
        beyond = distance > 0.0
        side = mixed(upright, xyz(y=1.0), xyz(1.0))
        return (
            (*cracks, Crack(distance=abs(distance), opened=marks["Green"] < share)),
            Fragment(
                address=xyz(piece.address["X"], piece.address["Y"], piece.address["Z"] * 2.0 + beyond), low=mixed(side * beyond, piece.low, cut), high=mixed(side * (1.0 - beyond), piece.high, cut)
            ),
        )

    whole = Fragment(address=xyz(slot, row, 1.0), low=low, high=high)
    return reduce(divided, range(divisions), (eldest, whole))


# --- [PROFILES]


def profile(value: Scalar, transition: tuple[Scalar, Scalar], /) -> Expr:
    """Remaps a range to zero to one with zero slope at either end."""
    lower, upper = transition
    return MapRange(interpolation_type="SMOOTHERSTEP", from_min=lower, from_max=upper).node(value)


def resolved(footprint_m: Scalar, pitch_m: Scalar, /) -> Expr:
    """Returns the remaining contrast of a feature at a sampling interval in the same units."""
    return 1.0 - profile(footprint_m, (math("MULTIPLY", pitch_m, 0.35), pitch_m))


def transition_above(value: Scalar, width: Scalar, /) -> Expr:
    """Fade above zero over a positive width or use a hard boundary."""
    return mixed(math("GREATER_THAN", width, 0.0), math("GREATER_THAN", value, 0.0), profile(value, (0.0, width)))


@overload
def strongest(fields: tuple[Scalar, Scalar, *tuple[Scalar, ...]], /) -> Expr: ...
@overload
def strongest(fields: Iterable[Scalar], /) -> Scalar: ...
def strongest(fields: Iterable[Scalar], /) -> Scalar:
    """Select the maximum field value, using zero for an empty collection."""
    values = iter(fields)
    return reduce(lambda a, b: math("MAXIMUM", a, b), values, next(values, 0.0))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
