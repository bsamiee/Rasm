"""Elementwise functions over expressions under their Python array API names, so one formula runs on arrays and in a graph.

Pass the module where a formula takes its array namespace, as numpy is passed for arrays.
"""

from math import e

from rasm.nodes.expressions.values import clamp, combine_xyz, elementwise, Expr, vector_math

from rasm.nodes.expressions import conditions

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [ROUNDING]


def abs(x: Expr, /) -> Expr:  # ruff: ignore[builtin-variable-shadowing]
    """Magnitude."""
    return elementwise("ABSOLUTE", x)


def ceil(x: Expr, /) -> Expr:
    """Least integer at or above."""
    return elementwise("CEIL", x)


def clip(x: Expr, low: Expr | float = 0.0, high: Expr | float = 1.0, /) -> Expr:
    """Holds a value between two limits."""
    return clamp(x, low, high)


def floor(x: Expr, /) -> Expr:
    """Greatest integer at or below."""
    return elementwise("FLOOR", x)


def maximum(x1: Expr, x2: Expr | float, /) -> Expr:
    """Greater value."""
    return elementwise("MAXIMUM", x1, x2)


def minimum(x1: Expr, x2: Expr | float, /) -> Expr:
    """Lesser value."""
    return elementwise("MINIMUM", x1, x2)


def negative(x: Expr, /) -> Expr:
    """Negation."""
    return -x


def sign(x: Expr, /) -> Expr:
    """1 above zero, -1 below it and 0 at it."""
    return elementwise("SIGN", x)


def trunc(x: Expr, /) -> Expr:
    """Integer part, toward zero."""
    return elementwise("TRUNC", x)


# --- [POWERS]


def exp(x: Expr, /) -> Expr:
    """Natural exponential."""
    return elementwise("EXPONENT", x)


def exp2(x: Expr, /) -> Expr:
    """Two raised to the power."""
    return elementwise("POWER", 2.0, x)


def hypot(x1: Expr, x2: Expr, /) -> Expr:
    """Length of the vector of `x1` and `x2`."""
    return vector_math("LENGTH", combine_xyz(x1, x2))


def log(x: Expr, /) -> Expr:
    """Natural logarithm."""
    return elementwise("LOGARITHM", x, e)


def log2(x: Expr, /) -> Expr:
    """Logarithm to base two."""
    return elementwise("LOGARITHM", x, 2.0)


def sqrt(x: Expr, /) -> Expr:
    """Square root."""
    return elementwise("SQRT", x)


def square(x: Expr, /) -> Expr:
    """Product with itself."""
    return x * x


# --- [TRIGONOMETRY]


def acos(x: Expr, /) -> Expr:
    """Inverse cosine in radians."""
    return elementwise("ARCCOSINE", x)


def asin(x: Expr, /) -> Expr:
    """Inverse sine in radians."""
    return elementwise("ARCSINE", x)


def atan(x: Expr, /) -> Expr:
    """Inverse tangent in radians."""
    return elementwise("ARCTANGENT", x)


def atan2(x1: Expr, x2: Expr, /) -> Expr:
    """Quadrant-aware inverse tangent of `x1 / x2`."""
    return elementwise("ARCTAN2", x1, x2)


def cos(x: Expr, /) -> Expr:
    """Cosine of radians."""
    return elementwise("COSINE", x)


def sin(x: Expr, /) -> Expr:
    """Sine of radians."""
    return elementwise("SINE", x)


def tan(x: Expr, /) -> Expr:
    """Tangent of radians."""
    return elementwise("TANGENT", x)


def tanh(x: Expr, /) -> Expr:
    """Hyperbolic tangent."""
    return elementwise("TANH", x)


# --- [CONDITIONS]


def greater(x1: Expr, x2: Expr | float, /) -> Expr:
    """1 where `x1` lies above `x2`."""
    return x1 > x2


def greater_equal(x1: Expr, x2: Expr | float, /) -> Expr:
    """1 where `x1` lies at or above `x2`."""
    return x1 >= x2


def less(x1: Expr, x2: Expr | float, /) -> Expr:
    """1 where `x1` lies below `x2`."""
    return x1 < x2


def less_equal(x1: Expr, x2: Expr | float, /) -> Expr:
    """1 where `x1` lies at or below `x2`."""
    return x1 <= x2


def logical_and(x1: Expr, x2: Expr, /) -> Expr:
    """1 where both conditions hold."""
    return x1 * x2


def logical_not(x: Expr, /) -> Expr:
    """1 where a condition does not hold."""
    return 1.0 - x


def logical_or(x1: Expr, x2: Expr, /) -> Expr:
    """1 where either condition holds."""
    return elementwise("MAXIMUM", x1, x2)


def where(condition: Expr, x1: Expr | float, x2: Expr | float, /) -> Expr:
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
