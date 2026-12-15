"""Collections built in full to test whether one item exists."""

from collections.abc import Iterable
from itertools import chain, filterfalse
from typing import override, Self

from mypy.nodes import (
    AssignmentExpr,
    AssignmentStmt,
    CallExpr,
    ComparisonExpr,
    DelStmt,
    DictionaryComprehension,
    Expression,
    ForStmt,
    GeneratorExpr,
    IntExpr,
    ListComprehension,
    MemberExpr,
    NameExpr,
    Node,
    OperatorAssignmentStmt,
    RefExpr,
    SetComprehension,
    SymbolNode,
    WhileStmt,
)
from refurb.checks.common import is_true_literal

from .consumption import populations
from .edits import Edit
from .patterns import captured
from .rules import File, Rule
from .symbols import classed, fullname, resolved
from .traversal import inert, walked

# --- [CONSTANTS] ------------------------------------------------------------------------

_COLLECTIONS = ("list(items)", "tuple(items)", "set(items)", "frozenset(items)", "dict(items)", "sorted(items)")
_LAZY = frozenset((fullname(filter), "builtins.map", fullname(filterfalse)))
_BINDERS = (AssignmentStmt, AssignmentExpr, OperatorAssignmentStmt, ForStmt, DelStmt, GeneratorExpr, DictionaryComprehension)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _built(expression: Expression, /) -> bool:
    """Whether an expression builds a collection in full: a comprehension, or a collection or sorted list of a generator or a lazy `filter` or `map`."""
    match captured(expression, *_COLLECTIONS):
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

        def source(items: Expression) -> RefExpr | None:
            """Named source a membership index is built from: the one sequence a comprehension iterates, or the argument of a collection call."""
            match items:
                case (
                    ListComprehension(generator=GeneratorExpr(sequences=[RefExpr() as named]))
                    | SetComprehension(generator=GeneratorExpr(sequences=[RefExpr() as named]))
                    | DictionaryComprehension(sequences=[RefExpr() as named])
                ):
                    return named
                case _:
                    return held if isinstance(held := captured(items, *_COLLECTIONS), RefExpr) else None

        def declared(binder: Node) -> Iterable[SymbolNode | None]:
            """Declarations the targets of an assignment, loop, deletion, or comprehension name."""
            match binder:
                case AssignmentStmt(lvalues=targets) | GeneratorExpr(indices=targets) | DictionaryComprehension(indices=targets):
                    return (found.node for target in targets for found in walked(target, NameExpr))
                case AssignmentExpr(target=target) | OperatorAssignmentStmt(lvalue=target) | ForStmt(index=target) | DelStmt(expr=target):
                    return (found.node for found in walked(target, NameExpr))
                case _:
                    return ()

        def loops() -> Iterable[tuple[tuple[Node, ...], tuple[Expression, ...]]]:
            """Parts each loop or comprehension evaluates once per item, with the targets its items bind."""
            return chain(
                (((found.body,), (found.index,)) for found in file.nodes(ForStmt)),
                (((found.expr, found.body), ()) for found in file.nodes(WhileStmt)),
                (
                    (
                        tuple(filter(None, (*chain.from_iterable(found.condlists), *found.sequences[1:], *((found.left_expr,) if isinstance(found, GeneratorExpr) else (found.key, found.value))))),
                        tuple(found.indices),
                    )
                    for found in file.nodes(GeneratorExpr, DictionaryComprehension)
                ),
            )

        def hoisted(items: Expression, named: RefExpr, parts: tuple[Node, ...], indices: tuple[Expression, ...]) -> bool:
            """Whether a loop builds the same index on every item: an inert build whose names no step of the loop rebinds, over a source no step can change."""
            own = frozenset(chain.from_iterable(map(declared, walked(items, GeneratorExpr, DictionaryComprehension))))
            written = frozenset(
                chain(chain.from_iterable(map(declared, chain.from_iterable(walked(part, *_BINDERS) for part in parts))), (found.node for index in indices for found in walked(index, NameExpr)))
            )
            fixed = (
                (info := classed(named)) is not None and info.has_base("typing.Collection") and not any(map(info.has_base, ("typing.MutableSequence", "typing.MutableSet", "typing.MutableMapping")))
            )
            mutated = not fixed and any(isinstance(call.callee, MemberExpr) and resolved(call.callee.expr) == resolved(named) for part in parts for call in walked(part, CallExpr))
            return inert(named if captured(items, *_COLLECTIONS) is named else items) and not mutated and not any(found.node in written - own for found in walked(items, NameExpr))

        repeated = tuple((frozenset(chain.from_iterable(walked(part, ComparisonExpr) for part in parts)), parts, indices) for parts, indices in loops())

        def counted(count: Expression) -> Expression | None:
            """The collection a count builds, or the generator `sum` adds one for each item of."""
            match captured(count, "sum(items)"):
                case GeneratorExpr(left_expr=left) as generator if (isinstance(left, IntExpr) and left.value == 1) or is_true_literal(left):
                    return generator
                case _:
                    return held if (held := captured(count, "len(items)")) is not None and _built(held) else None

        def member(part: Expression) -> tuple[Edit, ...]:
            match part, captured(part, "list(items)", "tuple(items)"):
                case (ListComprehension(generator=generator), _) | (_, GeneratorExpr() as generator) if _unobserved(generator):
                    return (Edit.of(part, f"({file.text(part)[1:-1]})" if isinstance(part, ListComprehension) else file.text(generator)),)
                case _:
                    return ()

        def existing(site: Expression, built: Expression, negation: str) -> tuple[Edit, ...]:
            """`any` over the last condition, which alone decides whether the collection holds an item."""
            match _generator(built) or _generator(captured(built, *_COLLECTIONS)):
                case GeneratorExpr(indices=[target, *_], condlists=[*_, [condition]]) as generator if _unobserved(generator):
                    test = Edit.of(condition)
                    clause = file.source.text[file.source.text.rindex("for", 0, file.source.offset(target.line, target.column)) : file.source.offset(*test.start)]
                    return (Edit.of(site, f"{negation}any({file.text(condition)} {clause[: clause.rindex('if')].rstrip()})"),)
                case _:
                    return ()

        coerced = {held["value"]: found for found, held in file.matches("bool(value)")}
        tests = tuple(file.matches("item in items", "item not in items"))
        rebuilt = frozenset(
            found
            for found, held in tests
            if (named := source(held["items"])) is not None
            for comparisons, parts, indices in repeated
            if found in comparisons and hoisted(held["items"], named, parts, indices)
        )
        members = tuple((found, member(held["items"])) for found, held in tests if found not in rebuilt and _built(held["items"]))
        counts = ((found, existing(found, held, "" if populated else "not ")) for found, count, populated in populations(file) if (held := counted(count)) is not None)
        truths = ((found, existing(coerced.get(found, found), found, "")) for found in file.truths if _built(found))
        return chain(
            (
                cls.at(
                    found,
                    f"`{file.line(found)}` builds every match to test whether one exists, call `any(<test> for <item> in <source>)`, negated for an emptiness test, with `<needle> == <item>` as `<test>` for membership",
                    edits,
                )
                for found, edits in (*members, *counts, *truths)
            ),
            (cls.at(found, f"`{file.line(found)}` rebuilds one index on every pass of its loop, build it once before the loop and test membership against that value") for found in rebuilt),
        )
