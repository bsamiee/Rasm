"""Elementwise functions over expressions under their Python array API names, so one formula runs on arrays and in a graph.

Pass the module where a formula takes its array namespace, as numpy is passed for arrays.
"""

from math import e

from rasm.nodes.expressions import conditions
from rasm.nodes.expressions.values import clamp, combine_xyz, elementwise, Expr, Input, vector_math

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [ROUNDING]


def abs(x: Input[float], /) -> Expr:  # ruff: ignore[builtin-variable-shadowing]
    """Magnitude."""
    return elementwise("ABSOLUTE", x)


def ceil(x: Input[float], /) -> Expr:
    """Least integer at or above."""
    return elementwise("CEIL", x)


def clip(x: Input[float], low: Input[float] = 0.0, high: Input[float] = 1.0, /) -> Expr:
    """Holds a value between two limits."""
    return clamp(x, low, high)


def floor(x: Input[float], /) -> Expr:
    """Greatest integer at or below."""
    return elementwise("FLOOR", x)


def maximum(x1: Input[float], x2: Input[float], /) -> Expr:
    """Greater value."""
    return elementwise("MAXIMUM", x1, x2)


def minimum(x1: Input[float], x2: Input[float], /) -> Expr:
    """Lesser value."""
    return elementwise("MINIMUM", x1, x2)


def negative(x: Input[float], /) -> Expr:
    """Negation."""
    return elementwise("MULTIPLY", x, -1.0)


def sign(x: Input[float], /) -> Expr:
    """1 above zero, -1 below it and 0 at it."""
    return elementwise("SIGN", x)


def trunc(x: Input[float], /) -> Expr:
    """Integer part, toward zero."""
    return elementwise("TRUNC", x)


# --- [POWERS]


def exp(x: Input[float], /) -> Expr:
    """Natural exponential."""
    return elementwise("EXPONENT", x)


def exp2(x: Input[float], /) -> Expr:
    """Two raised to the power."""
    return elementwise("POWER", 2.0, x)


def hypot(x1: Input[float], x2: Input[float], /) -> Expr:
    """Length of the vector of `x1` and `x2`."""
    return vector_math("LENGTH", combine_xyz(x1, x2))


def log(x: Input[float], /) -> Expr:
    """Natural logarithm."""
    return elementwise("LOGARITHM", x, e)


def log2(x: Input[float], /) -> Expr:
    """Logarithm to base two."""
    return elementwise("LOGARITHM", x, 2.0)


def sqrt(x: Input[float], /) -> Expr:
    """Square root."""
    return elementwise("SQRT", x)


def square(x: Input[float], /) -> Expr:
    """Product with itself."""
    return elementwise("MULTIPLY", x, x)


# --- [TRIGONOMETRY]


def acos(x: Input[float], /) -> Expr:
    """Inverse cosine in radians."""
    return elementwise("ARCCOSINE", x)


def asin(x: Input[float], /) -> Expr:
    """Inverse sine in radians."""
    return elementwise("ARCSINE", x)


def atan(x: Input[float], /) -> Expr:
    """Inverse tangent in radians."""
    return elementwise("ARCTANGENT", x)


def atan2(x1: Input[float], x2: Input[float], /) -> Expr:
    """Quadrant-aware inverse tangent of `x1 / x2`."""
    return elementwise("ARCTAN2", x1, x2)


def cos(x: Input[float], /) -> Expr:
    """Cosine of radians."""
    return elementwise("COSINE", x)


def sin(x: Input[float], /) -> Expr:
    """Sine of radians."""
    return elementwise("SINE", x)


def tan(x: Input[float], /) -> Expr:
    """Tangent of radians."""
    return elementwise("TANGENT", x)


def tanh(x: Input[float], /) -> Expr:
    """Hyperbolic tangent."""
    return elementwise("TANH", x)


# --- [CONDITIONS]


def greater(x1: Input[float], x2: Input[float], /) -> Expr:
    """1 where `x1` lies above `x2`."""
    return elementwise("GREATER_THAN", x1, x2)


def greater_equal(x1: Input[float], x2: Input[float], /) -> Expr:
    """1 where `x1` lies at or above `x2`."""
    return logical_not(less(x1, x2))


def less(x1: Input[float], x2: Input[float], /) -> Expr:
    """1 where `x1` lies below `x2`."""
    return elementwise("LESS_THAN", x1, x2)


def less_equal(x1: Input[float], x2: Input[float], /) -> Expr:
    """1 where `x1` lies at or below `x2`."""
    return logical_not(greater(x1, x2))


def logical_and(x1: Input[float], x2: Input[float], /) -> Expr:
    """1 where both conditions hold."""
    return elementwise("MULTIPLY", x1, x2)


def logical_not(x: Input[float], /) -> Expr:
    """1 where a condition does not hold."""
    return elementwise("SUBTRACT", 1.0, x)


def logical_or(x1: Input[float], x2: Input[float], /) -> Expr:
    """1 where either condition holds."""
    return elementwise("MAXIMUM", x1, x2)


def where(condition: Input[float], x1: Input[float], x2: Input[float], /) -> Expr:
    """`x1` where a condition holds, else `x2`."""
    return conditions.where(condition, x1, x2)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "abs",
    "acos",
    "asin",
    "atan",
    "atan2",
    "ceil",
    "clip",
    "cos",
    "exp",
    "exp2",
    "floor",
    "greater",
    "greater_equal",
    "hypot",
    "less",
    "less_equal",
    "log",
    "log2",
    "logical_and",
    "logical_not",
    "logical_or",
    "maximum",
    "minimum",
    "negative",
    "sign",
    "sin",
    "sqrt",
    "square",
    "tan",
    "tanh",
    "trunc",
    "where",
]
