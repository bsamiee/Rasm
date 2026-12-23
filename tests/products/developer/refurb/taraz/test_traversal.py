"""Traversal every Taraz walk shares: operation trees deeper than Python's recursion limit in native preorder."""

from functools import reduce
from sys import getrecursionlimit

from mypy.nodes import NameExpr, OpExpr

from refurb_taraz.traversal import walked

# --- [TESTS] ----------------------------------------------------------------------------


def test_an_operation_tree_past_the_recursion_limit_is_walked_left_to_right() -> None:
    """A left-nested `+` chain twice the recursion limit deep, with a right-nested `|` pair at its root, reaches every operand once, left before right."""
    operands = tuple(NameExpr(f"n{index}") for index in range(getrecursionlimit() * 2))
    tree = reduce(lambda chain, operand: OpExpr("+", chain, operand), operands[2:], OpExpr("+", operands[0], operands[1]))
    left, right = NameExpr("left"), NameExpr("right")
    assert walked(OpExpr("|", tree, OpExpr("|", left, right)), NameExpr) == (*operands, left, right)
