"""Elementwise functions over expressions under their Python array API names, so one formula runs on arrays and in a graph.

Pass the module where a formula takes its array namespace, as numpy is passed for arrays. A condition reads 1 where it holds and 0 elsewhere.
"""

from functools import partial
from math import e
from typing import Final

from rasm.nodes.expressions import conditions
from rasm.nodes.expressions.values import clamp, combine_xyz, elementwise, Expr, Input, vector_math

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [NODES]

abs: Final = partial(elementwise, "ABSOLUTE")  # ruff: ignore[builtin-variable-shadowing]
acos: Final = partial(elementwise, "ARCCOSINE")
asin: Final = partial(elementwise, "ARCSINE")
atan: Final = partial(elementwise, "ARCTANGENT")
atan2: Final = partial(elementwise, "ARCTAN2")
ceil: Final = partial(elementwise, "CEIL")
cos: Final = partial(elementwise, "COSINE")
exp: Final = partial(elementwise, "EXPONENT")
exp2: Final = partial(elementwise, "POWER", 2.0)
floor: Final = partial(elementwise, "FLOOR")
greater: Final = partial(elementwise, "GREATER_THAN")
less: Final = partial(elementwise, "LESS_THAN")
logical_and: Final = partial(elementwise, "MULTIPLY")
logical_not: Final = partial(elementwise, "SUBTRACT", 1.0)
logical_or: Final = partial(elementwise, "MAXIMUM")
maximum: Final = partial(elementwise, "MAXIMUM")
minimum: Final = partial(elementwise, "MINIMUM")
sign: Final = partial(elementwise, "SIGN")
sin: Final = partial(elementwise, "SINE")
sqrt: Final = partial(elementwise, "SQRT")
tan: Final = partial(elementwise, "TANGENT")
tanh: Final = partial(elementwise, "TANH")
trunc: Final = partial(elementwise, "TRUNC")

# --- [FORMULAS]


def clip(x: Input[float], low: Input[float] = 0.0, high: Input[float] = 1.0, /) -> Expr:
    """Holds a value between two limits."""
    return clamp(x, low, high)


def greater_equal(x1: Input[float], x2: Input[float], /) -> Expr:
    """1 where `x1` lies at or above `x2`."""
    return logical_not(less(x1, x2))


def hypot(x1: Input[float], x2: Input[float], /) -> Expr:
    """Length of the vector of `x1` and `x2`."""
    return vector_math("LENGTH", combine_xyz(x1, x2))


def less_equal(x1: Input[float], x2: Input[float], /) -> Expr:
    """1 where `x1` lies at or below `x2`."""
    return logical_not(greater(x1, x2))


def log(x: Input[float], /) -> Expr:
    """Natural logarithm."""
    return elementwise("LOGARITHM", x, e)


def log2(x: Input[float], /) -> Expr:
    """Logarithm to base two."""
    return elementwise("LOGARITHM", x, 2.0)


def negative(x: Input[float], /) -> Expr:
    """Negation."""
    return elementwise("MULTIPLY", x, -1.0)


def square(x: Input[float], /) -> Expr:
    """Product with itself."""
    return elementwise("MULTIPLY", x, x)


def where(condition: Input[float], x1: Input[float], x2: Input[float], /) -> Expr:
    """`x1` where a condition holds, else `x2`."""
    return conditions.where(condition, x1, x2)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
