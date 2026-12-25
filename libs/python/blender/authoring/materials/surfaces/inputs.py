"""Shader socket types, fallback values and arithmetic on literal or connected terms."""

from collections.abc import Callable
from typing import Annotated, overload, TYPE_CHECKING

import bpy
import msgspec

from rasm.nodes.expressions.lowering import folded
from rasm.nodes.expressions.terms import clamped, elementwise, Expr, Scalar, Term

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Factor = Annotated[Scalar, bpy.types.NodeSocketFloatFactor]
type Ior = Annotated[Scalar, msgspec.Meta(ge=1.0, le=3.0)]
type Color = Annotated[Term, bpy.types.NodeSocketColor]

# --- [OPERATIONS] -----------------------------------------------------------------------


def value_or[T](value: T | None, default: T, /) -> T:
    """Use the fallback only for an absent term, preserving zero and disconnected values."""
    return default if value is None else value


def given[T, R](apply: Callable[[T], R], value: T | None, /) -> R | None:
    """Applies a function to a stated value, leaving an absent one absent."""
    return None if value is None else apply(value)


@overload
def arithmetic(operation: "rna_enums.NodeMathItems", /, *operands: Scalar) -> Scalar: ...
@overload
def arithmetic(operation: "rna_enums.NodeMathItems", /, *operands: Term) -> Term: ...
def arithmetic(operation: "rna_enums.NodeMathItems", /, *operands: Term) -> Term:
    """Computes an operation on literals, or on connected terms the node that remains once those deciding nothing are left out."""
    return folded(elementwise(operation, *operands))


@overload
def product(first: Scalar, second: Scalar, /) -> Scalar: ...
@overload
def product(first: Term, second: Term, /) -> Term: ...
def product(first: Term, second: Term, /) -> Term:
    """Multiplies two terms."""
    return arithmetic("MULTIPLY", first, second)


@overload
def unit_factor(value: Expr, /) -> Expr: ...
@overload
def unit_factor(value: Term, /) -> Expr | float: ...
def unit_factor(value: Term, /) -> Expr | float:
    """Restricts a factor to its physical interval."""
    return min(1.0, max(0.0, value)) if isinstance(value, int | float) else clamped(value)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Color", "Factor", "Ior", "arithmetic", "given", "product", "unit_factor"]
