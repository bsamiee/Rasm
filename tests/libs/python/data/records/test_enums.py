"""Members that hold fields beside their text."""

import msgspec
import pytest

from rasm.records.enums import FieldEnum

# --- [FIXTURES] -------------------------------------------------------------------------


class _Severity(FieldEnum):
    LARGE = "large", "from the whole picture", (7.0, 6.0)
    SMALL = "small", "after enlarging", (9.5,)

    found: str
    leaves: tuple[float, ...]


# --- [TESTS] ----------------------------------------------------------------------------


def test_field_enum_reads_and_writes_its_text_and_holds_its_fields() -> None:
    """A codec sees the text alone, and the member it answers holds what its row states."""
    assert msgspec.json.decode(b'["small","large"]', type=tuple[_Severity, ...]) == (_Severity.SMALL, _Severity.LARGE)
    assert msgspec.json.encode({_Severity.LARGE: _Severity.SMALL}) == b'{"large":"small"}'
    assert [(member.value, member.found, member.leaves) for member in _Severity] == [("large", "from the whole picture", (7.0, 6.0)), ("small", "after enlarging", (9.5,))]


@pytest.mark.parametrize("row", [("a",), ("a", 1, 2)], ids=["too-few", "too-many"])
def test_field_enum_refuses_a_row_of_another_length(row: tuple[object, ...]) -> None:
    """A row that misses a field or states one too many fails with the class, before anything reads the member."""
    with pytest.raises(ValueError, match="argument 2"):

        class _Row(FieldEnum):
            A = row

            field: int
