"""Grouping order of rows."""

from rasm.records.mappings import grouped

# --- [TESTS] ----------------------------------------------------------------------------


def test_grouped_keeps_the_order_keys_and_values_first_appear() -> None:
    """Keys come out in first-seen order with their values in row order."""
    assert tuple(grouped((("b", 1), ("a", 2), ("b", 3), ("a", 2))).items()) == (("b", (1, 3)), ("a", (2, 2)))
