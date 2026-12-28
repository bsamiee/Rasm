"""Shader socket types, fallback values, and arithmetic on literal or connected terms."""

from collections.abc import Iterable
from functools import reduce
from typing import Annotated, overload, TYPE_CHECKING

import bpy
import msgspec

from rasm.nodes.expressions.simplification import simplified
from rasm.nodes.expressions.values import clamp, elementwise, Expr, Input, mix, socket_type_of

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


# --- [TYPES] ----------------------------------------------------------------------------

type Ior = Annotated[Input[float], msgspec.Meta(ge=1.0, le=3.0)]
type Color = Annotated[Input, bpy.types.NodeSocketColor]

# --- [OPERATIONS] -----------------------------------------------------------------------


def value_or[T](value: T | None, default: T, /) -> T:
    """Use the fallback only for an absent term, preserving zero and disconnected values."""
    return default if value is None else value


def ports(terms: Iterable[tuple[str, Input]], /) -> dict[str, Input]:
    """Collects the terms that are stated."""
    return {name: term for name, term in terms if term is not None}


@overload
def arithmetic(operation: "rna_enums.NodeMathItems", /, *operands: Input[float]) -> Input[float]: ...


@overload
def arithmetic(operation: "rna_enums.NodeMathItems", /, *operands: Input) -> Input: ...


def arithmetic(operation: "rna_enums.NodeMathItems", /, *operands: Input) -> Input:
    """Computes an operation on literals, or on connected terms the node that remains once those deciding nothing are left out."""
    return simplified(elementwise(operation, *operands))


@overload
def product(first: Input[float], second: Input[float], /) -> Input[float]: ...


@overload
def product(first: Input, second: Input, /) -> Input: ...


def product(first: Input, second: Input, /) -> Input:
    """Multiplies two terms."""
    return arithmetic("MULTIPLY", first, second)


def lanes(color: Input, /) -> tuple[Input[float], Input[float], Input[float]]:
    """Red, green and blue of a color, or X, Y and Z of a vector."""
    match color:
        case Expr(socket_type=bpy.types.NodeSocketVector):
            return color["X"], color["Y"], color["Z"]
        case Expr():
            return color["Red"], color["Green"], color["Blue"]
        case (int() | float() as red, int() | float() as green, int() | float() as blue, *_):
            return red, green, blue
        case _:
            raise TypeError(color)


def unit_factor(value: Input, /) -> Input[float]:
    """Restricts a factor to its physical interval."""
    return min(1.0, max(0.0, value)) if isinstance(value, int | float) else clamp(value)


def is_color(term: Input, /) -> bool:
    return socket_type_of(term) in {bpy.types.NodeSocketColor, bpy.types.NodeSocketVector}


def brightest(color: Input, /) -> Input[float]:
    """Brightest band of a color."""
    return reduce(lambda most, lane: arithmetic("MAXIMUM", most, lane), lanes(color))


def mean_share(share: Input, /) -> Input[float]:
    """Mean of the bands of a share, or the number that stands for all of them."""
    match share:
        case Expr() | int() | float() if not is_color(share):
            return share
        case _:
            red, green, blue = lanes(share)
            return product(arithmetic("ADD", arithmetic("ADD", red, green), blue), 1.0 / 3.0)


@overload
def blended(factor: Input[float], first: Input[float], second: Input[float], /) -> Input[float]: ...


@overload
def blended(factor: Input, first: Input, second: Input, /) -> Input: ...


def blended(factor: Input, first: Input, second: Input, /) -> Input:
    """Blends terms, equal ones, an end of the range and literals needing no node."""
    return simplified(mix(factor, first, second))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["value_or"]
