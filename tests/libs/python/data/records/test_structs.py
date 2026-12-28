"""Read-only arrays of `ArrayRecord`, tags and classes of `Case` unions, and enum members that hold fields beside their text."""

from expression import NOTHING, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import pytest

from rasm.records.fields import Positive
from rasm.records.structs import ArrayRecord, Case, case_types, FieldEnum

# --- [FIXTURES] -------------------------------------------------------------------------


class _ArrayHolder(ArrayRecord, frozen=True, kw_only=True):
    direct: NDArray[numpy.float64]
    optional: Option[NDArray[numpy.int32]] = NOTHING
    label: str = "plane"


class _Circle(Case, frozen=True, kw_only=True):
    radius: Positive


class _Box(Case, frozen=True, kw_only=True):
    width: Positive
    height: Positive


class _Solid[T](Case, frozen=True, kw_only=True, tag="solid"):
    base: T


type _Shape = _Circle | _Solid[_Box] | _Box


class _Severity(FieldEnum):
    LARGE = "large", "from the whole picture", (7.0, 6.0)
    SMALL = "small", "after enlarging", (9.5,)

    found: str
    leaves: tuple[float, ...]


# --- [TESTS] ----------------------------------------------------------------------------


def test_array_record_locks_direct_and_optional_arrays_while_preserving_other_fields() -> None:
    """`ArrayRecord` marks direct and `Some`-wrapped `ndarray` fields read-only at construction while leaving `NOTHING` and scalar fields untouched."""
    direct = numpy.array([1.0, 2.0], dtype=numpy.float64)
    optional = numpy.array([3, 4], dtype=numpy.int32)
    holder = _ArrayHolder(direct=direct, optional=Some(optional), label="keep")
    absent = _ArrayHolder(direct=numpy.array([5.0], dtype=numpy.float64))

    assert (holder.label, absent.optional) == ("keep", NOTHING)
    assert holder != _ArrayHolder(direct=numpy.array([1.0, 2.0], dtype=numpy.float64), optional=Some(numpy.array([3, 4], dtype=numpy.int32)), label="keep")

    with pytest.raises(ValueError, match="read-only"):
        holder.direct[0] = 9.0
    with pytest.raises(ValueError, match="read-only"):
        holder.optional.value[0] = 9


def test_case_union_roundtrips_with_class_name_kind_tag() -> None:
    """`Case` subclasses encode their exact class name under `kind` and decode back to the matching union variant."""
    shapes: tuple[_Circle | _Box, ...] = (_Circle(radius=2.5), _Box(width=3.0, height=4.0))
    encoded = msgspec.json.encode(shapes)
    assert [row["kind"] for row in msgspec.json.decode(encoded, type=list[dict[str, object]])] == ["_Circle", "_Box"]
    assert msgspec.json.decode(encoded, type=tuple[_Circle | _Box, ...]) == shapes


def test_case_types_lists_the_classes_of_a_union_by_tag_in_declaration_order() -> None:
    """A generic case answers its class, and a stated tag wins over the class name."""
    assert tuple(case_types(_Shape).items()) == (("_Circle", _Circle), ("solid", _Solid), ("_Box", _Box))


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
