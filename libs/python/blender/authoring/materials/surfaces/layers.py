"""Mix surface fields and compute the area of each material phase."""

from collections.abc import Callable, Mapping
from functools import reduce
from itertools import accumulate, starmap

from rasm.materials.surfaces.closures import Bsdf, bsdf_socket, stock_default
from rasm.materials.surfaces.inputs import product
from rasm.nodes.expressions.terms import Expr, math, mixed, Scalar, Term, vector

# --- [OPERATIONS] -----------------------------------------------------------------------


def mix_terms(factor: Scalar, first: Term, second: Term, /) -> Term:
    """Blend shader terms while preserving identical inputs and exact endpoints."""
    if factor == 0.0 or first == second:
        return first
    if factor == 1.0:
        return second
    if isinstance(factor, float) and isinstance(first, float | int) and isinstance(second, float | int):
        return first + factor * (second - first)
    return mixed(factor, first, second)


def layered[T](blend: Callable[[Scalar, T, T], T], factors: tuple[Scalar, ...], terms: tuple[T, ...], /) -> T:
    """Combine layers from the substrate outward using their coverage factors."""
    return reduce(lambda lower, layer: blend(layer[0], lower, layer[1]), zip(factors[1:], terms[1:], strict=True), terms[0])


def phase_areas(factors: tuple[Expr | float, ...], /) -> tuple[Term, ...]:
    """Return the visible area of each phase after occlusion by higher layers."""
    remaining = accumulate((1.0 - factor for factor in reversed(factors[1:])), product, initial=1.0)
    return tuple(starmap(product, zip(reversed(factors), remaining, strict=True)))[::-1]


def mix_fields(ports: Mapping[str, str], kind: Bsdf, factors: tuple[Scalar, ...], phases: tuple[dict[str, Term], ...], /) -> dict[str, Term]:
    """Blend material fields using the appropriate rule for normals, roughness and scalar channels."""
    return {
        name: _phase_mix(name, factors, tuple(_phase_term(ports, kind, phase, name) for phase in phases))
        for name in dict.fromkeys(name for phase in phases for name in phase)
        if name not in {"conductor_ior", "conductor_extinction"}
    }


def _phase_term(ports: Mapping[str, str], kind: Bsdf, phase: Mapping[str, Term], name: str, /) -> Term:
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


def _phase_mix(name: str, factors: tuple[Scalar, ...], terms: tuple[Term, ...], /) -> Term:
    if all(term == terms[0] for term in terms[1:]):
        return terms[0]
    match name:
        case "roughness" | "coat_roughness":
            return math("POWER", layered(mix_terms, factors, tuple(math("POWER", term, 4.0) for term in terms)), 0.25)
        case "normal" | "coat_normal" | "tangent" | "coat_tangent":
            return vector("NORMALIZE", layered(mix_terms, factors, terms))
        case _:
            return layered(mix_terms, factors, terms)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["layered", "mix_terms", "phase_areas"]
