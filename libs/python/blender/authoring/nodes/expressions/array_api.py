"""Array API operations on socket expressions."""

from functools import partial
from math import e
from typing import Final

from rasm.nodes.expressions.choices import where
from rasm.nodes.expressions.terms import clamped, Expr, math, vector, xyz

# --- [TYPES] ----------------------------------------------------------------------------


class ExpressionNamespace:
    """Elementwise functions over expressions under their Array API names, `EXPRESSIONS` the namespace a map written over numpy takes."""

    sqrt = staticmethod(partial(math, "SQRT"))
    sin = staticmethod(partial(math, "SINE"))
    cos = staticmethod(partial(math, "COSINE"))
    asin = staticmethod(partial(math, "ARCSINE"))
    atan2 = staticmethod(partial(math, "ARCTAN2"))
    floor = staticmethod(partial(math, "FLOOR"))
    minimum = staticmethod(partial(math, "MINIMUM"))
    maximum = staticmethod(partial(math, "MAXIMUM"))
    logical_or = staticmethod(partial(math, "MAXIMUM"))
    less = staticmethod(partial(math, "LESS_THAN"))
    greater = staticmethod(partial(math, "GREATER_THAN"))
    logical_and = staticmethod(partial(math, "MULTIPLY"))
    clip = staticmethod(clamped)
    where = staticmethod(where)

    @staticmethod
    def negative(x: Expr, /) -> Expr:
        """Negation in the operand's shape."""
        return -x

    @staticmethod
    def abs(x: Expr, /) -> Expr:
        """Magnitude of every component."""
        return abs(x)

    @staticmethod
    def hypot(x1: Expr, x2: Expr, /) -> Expr:
        """Length of the vector of `x1` and `x2`."""
        return vector("LENGTH", xyz(x1, x2))

    @staticmethod
    def log(x: Expr, /) -> Expr:
        """Natural logarithm."""
        return math("LOGARITHM", x, e)

    @staticmethod
    def exp2(x: Expr, /) -> Expr:
        """Two raised to the power."""
        return math("POWER", 2.0, x)

    @staticmethod
    def less_equal(x1: Expr, x2: Expr | float, /) -> Expr:
        """1 where `x1` lies at or below `x2`."""
        return 1.0 - (x1 > x2)

    @staticmethod
    def greater_equal(x1: Expr, x2: Expr | float, /) -> Expr:
        """1 where `x1` lies at or above `x2`."""
        return 1.0 - (x1 < x2)


EXPRESSIONS: Final = ExpressionNamespace()

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["EXPRESSIONS", "ExpressionNamespace"]
