"""Shader socket types, fallback values and multiplication of literal or connected factors."""

from typing import Annotated, overload

import bpy
import msgspec

from rasm.nodes.expressions.terms import Expr, math, Scalar, Term

# --- [TYPES] ----------------------------------------------------------------------------

type Factor = Annotated[Scalar, bpy.types.NodeSocketFloatFactor]
type Ior = Annotated[Scalar, msgspec.Meta(ge=1.0, le=3.0)]
type Color = Annotated[Term, bpy.types.NodeSocketColor]

# --- [OPERATIONS] -----------------------------------------------------------------------


def value_or[T](value: T | None, default: T, /) -> T:
    """Use the fallback only for an absent term, preserving zero and disconnected values."""
    return default if value is None else value


@overload
def product(first: Scalar, second: Scalar, /) -> Scalar: ...
@overload
def product(first: Term, second: Term, /) -> Term: ...
def product(first: Term, second: Term, /) -> Term:
    """Multiplies scalar terms and folds literal identities."""
    match first, second:
        case (0.0, _) | (_, 0.0 | None):
            return 0.0
        case 1.0, _:
            return second
        case _, 1.0:
            return first
        case ((int() | float()), (int() | float())):
            return first * second
        case _:
            return math("MULTIPLY", first, second)


@overload
def unit_factor(value: Expr, /) -> Expr: ...
@overload
def unit_factor(value: Term, /) -> Expr | float: ...
def unit_factor(value: Term, /) -> Expr | float:
    """Restricts a factor to its physical interval."""
    return min(1.0, max(0.0, value)) if isinstance(value, int | float) else math("MULTIPLY", value, 1.0, clamp=True)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Color", "Factor", "Ior", "product", "unit_factor"]
