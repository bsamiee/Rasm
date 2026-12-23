"""Sample periodic surface coordinates, metric noise and marked sites."""

from collections.abc import Iterable
from functools import reduce
from itertools import product, starmap
from math import sqrt, tau
from typing import overload

import bpy
import msgspec

from rasm.nodes.expressions.terms import Expr, math, mixed, Scalar, Term, vector, xyz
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


# --- [OPERATIONS] -----------------------------------------------------------------------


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
            settings = {Voronoi.randomness: randomness}.get
            distance = Voronoi(scale=1.0).node(sample, socket="Distance", linked=settings)
            center = distance.at("Position", bpy.types.NodeSocketVector)
            site_m = (center - shift) * pitch
            offset = (sample - center) * pitch
            minimum_pitch = math("MINIMUM", pitch["X"], math("MINIMUM", pitch["Y"], pitch["Z"]))
            support = Voronoi(scale=1.0, feature="N_SPHERE_RADIUS").node(sample, socket="Radius", linked=settings)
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


def profile(value: Scalar, transition: tuple[Scalar, Scalar], /) -> Expr:
    """Remaps a range to zero to one with zero slope at either end."""
    lower, upper = transition
    return MapRange(interpolation_type="SMOOTHERSTEP").node(value, socket="Result", linked={MapRange.from_min: lower, MapRange.from_max: upper}.get)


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

__all__ = ["MarkedSite", "PeriodicChart", "marked_sites", "metric_noise", "periodic_coordinates", "profile", "resolved"]
