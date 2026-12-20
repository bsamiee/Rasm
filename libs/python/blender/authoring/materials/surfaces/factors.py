"""Multiply and clamp constant or connected shader inputs."""

from typing import overload

from rasm.nodes.expressions.terms import Expr, math, Term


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


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["product", "unit_factor"]
