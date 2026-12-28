"""Mix surface fields and compute the area of each material phase."""

from collections.abc import Callable, Mapping
from functools import reduce
from itertools import accumulate, starmap
from typing import Final

from rasm.nodes.expressions.simplification import simplified
from rasm.nodes.expressions.values import Expr, Input, math, mix, vector_math

from rasm.materials.surfaces.closures import Bsdf, bsdf_socket, stock_default
from rasm.materials.surfaces.inputs import arithmetic, product

# --- [VALUES] ---------------------------------------------------------------------------

_SHARES: Final[Mapping[str, str]] = {"coat": "coat_weight", "film": "film_weight", "fuzz": "fuzz", "subsurface": "subsurface_weight", "transmission": "transmission_weight"}

# --- [OPERATIONS] -----------------------------------------------------------------------


def mix_terms(factor: Input[float], first: Input, second: Input, /) -> Input:
    """Blends shader terms, equal ones, an end of the range and literals needing no node."""
    return simplified(mix(factor, first, second))


def layered[T](blend: Callable[[Input[float], T, T], T], factors: tuple[Input[float], ...], terms: tuple[T, ...], /) -> T:
    """Combine layers from the substrate outward using their coverage factors."""
    return reduce(lambda lower, layer: blend(layer[0], lower, layer[1]), zip(factors[1:], terms[1:], strict=True), terms[0])


def phase_areas(factors: tuple[Expr | float, ...], /) -> tuple[Input, ...]:
    """Return the visible area of each phase after occlusion by higher layers."""
    remaining = accumulate((1.0 - factor for factor in reversed(factors[1:])), product, initial=1.0)
    return tuple(starmap(product, zip(reversed(factors), remaining, strict=True)))[::-1]


def mix_fields(ports: Mapping[str, str], kind: Bsdf, factors: tuple[Input[float], ...], phases: tuple[dict[str, Input], ...], /) -> dict[str, Input]:
    """Averages the properties of phases that share a point, those of a lobe by the area it covers, so a coat over half a point keeps its thickness."""

    def held(name: str, /) -> tuple[Input, ...]:
        return tuple(_phase_term(ports, kind, phase, name) for phase in phases)

    def shares(name: str, /) -> tuple[Input[float], ...]:
        lobe = _SHARES.get(name.partition("_")[0], name)
        return factors if name in {lobe, "coat_height_m"} else _weighted(factors, tuple(value if isinstance(value, float | int | Expr) else 0.0 for value in held(lobe)))

    names = dict.fromkeys(name for phase in phases for name in phase if name not in {"conductor_ior", "conductor_extinction"})
    return {name: _phase_mix(name, shares(name), held(name)) for name in names}


def _weighted(factors: tuple[Input[float], ...], weights: tuple[Input[float], ...], /) -> tuple[Input[float], ...]:
    """Turns coverage by whole layers into coverage by the share of each layer that `weights` state."""
    if all(weight == weights[0] for weight in weights[1:]):
        return factors

    def widened(held: tuple[Input[float], Input[float]], row: tuple[Input[float], Input[float]], /) -> tuple[Input[float], Input[float]]:
        (_, whole), (factor, weight) = held, row
        layer = product(factor, weight)
        total = arithmetic("ADD", product(whole, arithmetic("SUBTRACT", 1.0, factor)), layer)
        return arithmetic("DIVIDE", layer, total), total

    return tuple(share for share, _ in accumulate(zip(factors[1:], weights[1:], strict=True), widened, initial=(factors[0], weights[0])))


def _phase_term(ports: Mapping[str, str], kind: Bsdf, phase: Mapping[str, Input], name: str, /) -> Input:
    if name in phase:
        return phase[name]
    match name:
        case "coat_normal":
            return phase["normal"]
        case "coat_height_m":
            return phase["height_m"]
        case "coverage" | "cutout":
            return 1.0
        case "tangent" | "coat_tangent":
            return (0.0, 0.0, 0.0)
        case _ if (role := ports.get(name)) is not None and (socket := bsdf_socket(kind, role)) is not None:
            return stock_default(kind, socket)
        case _:
            return 0.0


def _phase_mix(name: str, factors: tuple[Input[float], ...], terms: tuple[Input, ...], /) -> Input:
    if all(term == terms[0] for term in terms[1:]):
        return terms[0]
    match name:
        case "roughness" | "coat_roughness":
            return math("POWER", layered(mix_terms, factors, tuple(math("POWER", term, 4.0) for term in terms)), 0.25)
        case "substrate_ior" | "coat_ior" | "film_ior":
            amplitude = layered(mix_terms, factors, tuple(math("POWER", math("DIVIDE", math("SUBTRACT", term, 1.0), math("ADD", term, 1.0)), 2.0) for term in terms))
            root = math("SQRT", amplitude)
            return math("DIVIDE", math("ADD", 1.0, root), math("SUBTRACT", 1.0, root))
        case "normal" | "coat_normal" | "tangent" | "coat_tangent":
            return vector_math("NORMALIZE", layered(mix_terms, factors, terms))
        case _:
            return layered(mix_terms, factors, terms)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["layered", "mix_terms", "phase_areas"]
