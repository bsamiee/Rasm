"""Array API operations on socket expressions."""

from functools import partial
from math import e
from typing import Final

from rasm.nodes.expressions.choices import where
from rasm.nodes.expressions.terms import clamped, elementwise, Expr, vector, xyz

# --- [TYPES] ----------------------------------------------------------------------------


class ExpressionNamespace:
    """Elementwise functions over expressions under their Array API names, `EXPRESSIONS` the namespace a map written over numpy takes."""

    abs = staticmethod(partial(elementwise, "ABSOLUTE"))
    asin = staticmethod(partial(elementwise, "ARCSINE"))
    atan2 = staticmethod(partial(elementwise, "ARCTAN2"))
    clip = staticmethod(clamped)
    cos = staticmethod(partial(elementwise, "COSINE"))
    exp2 = staticmethod(partial(elementwise, "POWER", 2.0))
    floor = staticmethod(partial(elementwise, "FLOOR"))
    greater = staticmethod(partial(elementwise, "GREATER_THAN"))
    less = staticmethod(partial(elementwise, "LESS_THAN"))
    logical_and = staticmethod(partial(elementwise, "MULTIPLY"))
    logical_or = staticmethod(partial(elementwise, "MAXIMUM"))
    maximum = staticmethod(partial(elementwise, "MAXIMUM"))
    minimum = staticmethod(partial(elementwise, "MINIMUM"))
    negative = staticmethod(partial(elementwise, "MULTIPLY", -1.0))
    sin = staticmethod(partial(elementwise, "SINE"))
    sqrt = staticmethod(partial(elementwise, "SQRT"))
    where = staticmethod(where)

    @staticmethod
    def hypot(x1: Expr, x2: Expr, /) -> Expr:
        """Length of the vector of `x1` and `x2`."""
        return vector("LENGTH", xyz(x1, x2))

    @staticmethod
    def log(x: Expr, /) -> Expr:
        """Natural logarithm."""
        return elementwise("LOGARITHM", x, e)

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
