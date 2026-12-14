"""TRZ105: type tests against RNA collection structs, which no `bpy_prop_collection` value matches, typed as Blender's Python 3.13 runs them."""

from collections.abc import Callable
from functools import reduce
from sys import getrecursionlimit
from textwrap import dedent

from mypy.nodes import ARG_POS, Block, CallExpr, ClassDef, Expression, ExpressionStmt, MypyFile, NameExpr, OpExpr, SymbolTable, TupleExpr, TypeInfo
import pytest
from refurb.settings import Settings
from refurb_taraz.bpy_collections import ErrorCollectionTypeTest
lazy from refurb.error import Error

# --- [CONSTANTS] ------------------------------------------------------------------------

RULES = (ErrorCollectionTypeTest,)
CASES = frozendict(
    tested=dedent("""\
        import bpy

        Stack = bpy.types.ObjectModifiers
        Kinds = Stack | object

        def tested(item: object) -> tuple[bool, ...]:
            return (
                isinstance(item, bpy.types.ObjectModifiers),  # expect: TRZ105 `bpy.types.ObjectModifiers`
                issubclass(type(item), bpy.types.ObjectModifiers),  # expect: TRZ105 `bpy.types.ObjectModifiers`
                isinstance(item, (bpy.types.Object, (bpy.types.ObjectModifiers, bpy.types.bpy_prop_collection | bpy.types.ObjectModifiers))),  # expect: TRZ105 @46 `bpy.types.ObjectModifiers`; TRZ105 @105 `bpy.types.ObjectModifiers`
                isinstance(item, Stack),  # expect: TRZ105 `bpy.types.ObjectModifiers`
                isinstance(item, Kinds),  # expect: TRZ105 `bpy.types.ObjectModifiers`
            )

        def matched(item: object) -> bool:
            match item:
                case bpy.types.ObjectModifiers():  # expect: TRZ105 `bpy.types.ObjectModifiers`
                    return True
                case _:
                    return False
    """)
)

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.parametrize("version", ["3.13"], scope="module")
def test_a_type_test_naming_a_collection_struct_reports_where_its_owner_or_the_collection_base_passes(unmatched: frozendict[str, tuple[tuple[str, ...], tuple[str, ...]]], case: str) -> None:
    """`isinstance`, `issubclass`, and a class pattern naming the collection struct report once per reference, inside nested tuples and `|` unions and through a class alias and a union alias, and the owning `Object` or the `bpy_prop_collection` base every collection value matches passes."""
    assert unmatched[case] == ((), ())


@pytest.mark.parametrize(
    "combined", [pytest.param(lambda left, right: TupleExpr([left, right]), id=TupleExpr.__name__), pytest.param(lambda left, right: OpExpr("|", left, right), id=OpExpr.__name__)]
)
def test_collection_references_past_the_recursion_limit_each_report(combined: Callable[[Expression, Expression], Expression]) -> None:
    """A type test nesting the struct twice Python's recursion limit deep reports every reference."""

    def declared(name: str) -> TypeInfo:
        declaration = ClassDef(name, Block([]))
        declaration.fullname = f"bpy.types.{name}"
        return TypeInfo(SymbolTable(), declaration, "bpy.types")

    owners = [declared(name) for name in ("ObjectModifiers", "bpy_prop_collection", "bpy_struct")]
    owners[0].mro = owners
    reference = NameExpr(owners[0].name)
    reference.node = owners[0]
    depth = getrecursionlimit() * 2
    tested = reduce(lambda tested, _: combined(tested, reference), range(1, depth), combined(reference, reference))
    callee = NameExpr("isinstance")
    callee.fullname = "builtins.isinstance"
    errors: list[Error] = []
    ErrorCollectionTypeTest.check(MypyFile([ExpressionStmt(CallExpr(callee, [NameExpr("item"), tested], [ARG_POS, ARG_POS], []))], []), errors, Settings())
    assert len(errors) == depth + 1
