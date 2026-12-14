"""Collections built in full to test whether one item exists."""

from collections.abc import Iterable
from itertools import chain, filterfalse
from typing import override, Self

from mypy.nodes import (
    CallExpr,
    ComparisonExpr,
    DictionaryComprehension,
    Expression,
    ForStmt,
    GeneratorExpr,
    IntExpr,
    ListComprehension,
    MemberExpr,
    NameExpr,
    Node,
    RefExpr,
    SetComprehension,
    WhileStmt,
)
from refurb.checks.common import is_true_literal

from .consumption import argument, population
from .edits import Edit
from .rules import File, Rule
from .symbols import classed, fullname
from .traversal import inert, walked

# --- [CONSTANTS] ------------------------------------------------------------------------

_SEQUENCES = frozenset(map(fullname, (list, tuple)))
_COLLECTIONS = _SEQUENCES | frozenset(map(fullname, (set, frozenset, dict, sorted)))
_LAZY = frozenset((fullname(filter), "builtins.map", fullname(filterfalse)))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _built(expression: Expression, /) -> bool:
    """Whether an expression builds a collection in full: a comprehension, or a collection or sorted list of a generator or a lazy `filter` or `map`."""
    match argument(expression, _COLLECTIONS):
        case GeneratorExpr():
            return True
        case CallExpr(callee=RefExpr(fullname=name)):
            return name in _LAZY
        case _:
            return isinstance(expression, ListComprehension | SetComprehension | DictionaryComprehension)


def _generator(expression: Expression | None, /) -> GeneratorExpr | None:
    match expression:
        case GeneratorExpr():
            return expression
        case ListComprehension(generator=generator) | SetComprehension(generator=generator):
            return generator
        case _:
            return None


def _counted(count: Expression, /) -> GeneratorExpr | Expression | None:
    """The collection a count builds, or the generator `sum` adds one for each item of."""
    match argument(count, ("builtins.len", "builtins.sum")), count:
        case GeneratorExpr(left_expr=left) as generator, _ if (isinstance(left, IntExpr) and left.value == 1) or is_true_literal(left):
            return generator
        case Expression() as held, CallExpr(callee=RefExpr(fullname="builtins.len")) if _built(held):
            return held
        case _:
            return None


def _unobserved(generator: GeneratorExpr, /) -> bool:
    """Whether stopping early shows: each source is a collection, whose iteration leaves nothing consumed, and each element and condition is inert."""
    return (
        not any(generator.is_async)
        and all((info := classed(sequence)) is not None and info.has_base("typing.Collection") for sequence in generator.sequences)
        and all(map(inert, (generator.left_expr, *generator.sequences[1:], *chain.from_iterable(generator.condlists))))
    )


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorMaterializedTest(Rule):
    """Collection built in full to learn whether it holds an item, where `any` and a generator stop at the first.

    Bad:

    ```
    if [row for row in rows if row.failed]:
        ...
    ```

    Good:

    ```
    if any(row.failed for row in rows):
        ...
    ```
    """

    code = 121
    categories = ("iterable",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports each collection built for a truth test, a count compared with zero or one, or a membership test, one a loop rebuilds from a name aside, as an index hoisted out of the loop answers it."""

        def repeated() -> frozenset[Node]:
            """Comparisons a loop or comprehension evaluates once per item."""
            parts = chain(
                chain.from_iterable((found.body, *((found.expr,) if isinstance(found, WhileStmt) else ())) for found in file.nodes(ForStmt, WhileStmt)),
                chain.from_iterable(
                    (*chain.from_iterable(found.condlists), *found.sequences[1:], *((found.left_expr,) if isinstance(found, GeneratorExpr) else (found.key, found.value)))
                    for found in file.nodes(GeneratorExpr, DictionaryComprehension)
                ),
            )
            return frozenset(chain.from_iterable(walked(part, ComparisonExpr) for part in parts))

        def indexed(part: Expression) -> bool:
            """Whether a comprehension iterates one named source."""
            sequences = (
                part.sequences if isinstance(part, DictionaryComprehension) else () if (generator := _generator(part)) is None or argument(part, _COLLECTIONS) is not None else generator.sequences
            )
            return len(sequences) == 1 and isinstance(sequences[0], NameExpr | MemberExpr)

        def member(part: Expression) -> tuple[Edit, ...]:
            match part, argument(part, _SEQUENCES):
                case (ListComprehension(generator=generator), _) | (_, GeneratorExpr() as generator) if _unobserved(generator):
                    return (Edit.of(part, f"({file.text(part)[1:-1] if isinstance(part, ListComprehension) else file.text(generator)})"),)
                case _:
                    return ()

        def existing(site: Expression, built: Expression, negation: str) -> tuple[Edit, ...]:
            """`any` over the last condition, which alone decides whether the collection holds an item."""
            match _generator(built) or _generator(argument(built, _COLLECTIONS)):
                case GeneratorExpr(indices=[target, *_], condlists=[*_, [condition]]) as generator if _unobserved(generator):
                    test = Edit.of(condition)
                    clause = file.source.text[file.source.text.rindex("for", 0, file.source.offset(target.line, target.column)) : file.source.offset(*test.start)]
                    return (Edit.of(site, f"{negation}any({file.text(condition)} {clause[: clause.rindex('if')].rstrip()})"),)
                case _:
                    return ()

        coerced = {call.args[0]: call for _, call in file.calls(("builtins.bool",)) if len(call.args) == 1}
        members = tuple(
            (found, member(part))
            for found in file.nodes(ComparisonExpr)
            for operator, part in (*zip(found.operators, found.operands[1:]),)[:1]
            if len(found.operators) == 1 and operator in {"in", "not in"} and _built(part) and not (indexed(part) and found in repeated())
        )
        counts = (
            (found, existing(found, held, "" if populated else "not "))
            for found in file.nodes(ComparisonExpr)
            for count, populated in filter(None, (population(found),))
            if (held := _counted(count)) is not None
        )
        truths = ((found, existing(coerced.get(found, found), found, "")) for found in file.truths if _built(found))
        return (
            cls.at(
                found,
                f"`{file.line(found)}` builds every match to test whether one exists, call `any(<test> for <item> in <source>)`, negated for an emptiness test, with `<needle> == <item>` as `<test>` for membership",
                edits,
            )
            for found, edits in (*members, *counts, *truths)
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorMaterializedTest",)
