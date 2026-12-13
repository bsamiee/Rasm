"""Searches that collect every result to read or test one: regex match lists, filesystem listings read for one entry, and collections built to test whether any item exists."""

from collections.abc import Callable
import glob
from itertools import chain, filterfalse

from mypy.nodes import (
    ArgKind,
    AssertStmt,
    AssignmentStmt,
    BreakStmt,
    CallExpr,
    ComparisonExpr,
    ConditionalExpr,
    DictionaryComprehension,
    Expression,
    ForStmt,
    GeneratorExpr,
    IfStmt,
    IndexExpr,
    IntExpr,
    ListComprehension,
    ListExpr,
    MatchStmt,
    MemberExpr,
    MypyFile,
    NameExpr,
    Node,
    OpExpr,
    RefExpr,
    ReturnStmt,
    SetComprehension,
    StarExpr,
    StrExpr,
    TupleExpr,
    UnaryExpr,
    Var,
    WhileStmt,
)

from refurb.error import Error

from ._findings import called, fullname, RasmError, spelled
from ._loops import Collected, descended

# --- [CONSTANTS] ------------------------------------------------------------------------

_COPIES = frozenset(map(fullname, (list, tuple)))
_ITERATORS = frozenset(map(fullname, (iter, aiter)))
_INDEXES = frozenset(map(fullname, (list, tuple, set, frozenset, dict, sorted)))
_LAZY = frozenset(map(fullname, (filter, map, filterfalse)))
_LENGTH = frozenset((fullname(len),))
_TRUTH = frozenset((fullname(bool),))
_SORTED_GLOB = fullname(glob.glob)
_REGEX = frozenset(("re", "regex"))
_LISTINGS = frozenset(("glob", "rglob", "iterdir", "scandir"))
_PATTERNS = frozenset(("glob", "rglob"))
_WILDCARDS = frozenset("*?[")

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorCollectedSearch(RasmError):
    """Search collecting every result to read or test one, in place of the call returning one result or the test stopping at the first.

    Bad:

    ```
    first = re.findall(pattern, text)[0]
    newest = sorted(folder.glob("*.log"))[-1]
    if [row for row in rows if row.failed]: ...
    ```

    Good:

    ```
    first = re.search(pattern, text)
    newest = folder / "current.log"
    if any(row.failed for row in rows): ...
    ```
    """

    code = 111
    categories = ("iterable",)


# --- [COMPOSITION] ----------------------------------------------------------------------


def check(node: MypyFile, errors: list[Error]) -> None:
    """Reports each regex match list read for its first item, tested, or counted against zero or one, each filesystem listing read for its first or last entry or left at its first entry, and each collection built to test whether one item exists or holds a needle."""
    nodes = Collected(
        node,
        (
            AssertStmt,
            AssignmentStmt,
            CallExpr,
            ComparisonExpr,
            ConditionalExpr,
            DictionaryComprehension,
            ForStmt,
            GeneratorExpr,
            IfStmt,
            IndexExpr,
            MatchStmt,
            NameExpr,
            UnaryExpr,
            WhileStmt,
        ),
    ).nodes

    def calling(expression: Expression, names: frozenset[str]) -> Expression | None:
        """The single positional argument of a call to one of the named declarations."""
        match expression:
            case CallExpr(callee=RefExpr(fullname=name), args=[part], arg_kinds=[ArgKind.ARG_POS]) if name in names:
                return part
            case _:
                return None

    def copied(expression: Expression, source: Callable[[Expression], Expression | None]) -> Expression | None:
        """The source a whole copy reads: `list` or `tuple` of it, a display spreading it alone, or the source itself."""
        match expression:
            case ListExpr(items=[StarExpr(expr=part)]) | TupleExpr(items=[StarExpr(expr=part)]):
                return source(part)
            case _:
                return source(expression) if (part := calling(expression, _COPIES)) is None else source(part)

    def first(found: Node, source: Callable[[Expression], Expression | None]) -> Expression | None:
        """The source a statement or expression takes the first item of: `next` over it or an iterator of a copy, `[0]` of a copy, or `first, *_ =` from a copy."""
        match found:
            case CallExpr(callee=RefExpr(fullname="builtins.next" | "builtins.anext"), args=[part, *_]):
                return source(part) if (iterated := calling(part, _ITERATORS)) is None else copied(iterated, source)
            case IndexExpr(base=part, index=IntExpr(value=0)) | AssignmentStmt(lvalues=[TupleExpr(items=[NameExpr(), StarExpr()]) | ListExpr(items=[NameExpr(), StarExpr()])], rvalue=part):
                return copied(part, source)
            case _:
                return None

    def matches(expression: Expression, *names: str) -> Expression | None:
        """A call collecting every match: a regex module function or compiled pattern method of the names."""
        resolved = called(expression.callee) if isinstance(expression, CallExpr) else ""
        return expression if resolved.partition(".")[0] in _REGEX and resolved.rpartition(".")[2] in names else None

    def every(expression: Expression) -> Expression | None:
        return matches(expression, "findall", "finditer")

    def listed(expression: Expression) -> bool:
        """Whether an expression is a regex match list: `findall`, or a copy of `finditer`."""
        return matches(expression, "findall") is not None or ((part := calling(expression, _COPIES)) is not None and matches(part, "finditer") is not None)

    def query(expression: Expression) -> Expression | None:
        """A filesystem listing in filesystem order: `glob`, `rglob`, `iterdir`, or `scandir`, less the sorted `glob.glob` and a pattern without a wildcard."""
        resolved = called(expression.callee) if isinstance(expression, CallExpr) else ""
        method = resolved.rpartition(".")[2]
        literal = next(iter(expression.args), None) if isinstance(expression, CallExpr) else None
        return expression if method in _LISTINGS and resolved != _SORTED_GLOB and not (method in _PATTERNS and isinstance(literal, StrExpr) and not _WILDCARDS & set(literal.value)) else None

    def searched(expression: Expression) -> Expression | None:
        """The listing a search reads: the listing, or the first one a generator or list comprehension iterates."""
        match expression:
            case GeneratorExpr(sequences=sequences) | ListComprehension(generator=GeneratorExpr(sequences=sequences)):
                return next(filter(None, map(query, sequences)), None)
            case _:
                return query(expression)

    def built(expression: Expression) -> bool:
        """Whether an expression builds a collection in full: a comprehension, or a collection or sorted list of a generator or a lazy `filter` or `map`."""
        part = calling(expression, _INDEXES)
        return isinstance(expression, ListComprehension | SetComprehension | DictionaryComprehension) or isinstance(part, GeneratorExpr) or (
            isinstance(part, CallExpr) and isinstance(part.callee, RefExpr) and part.callee.fullname in _LAZY
        )

    def counted(expression: Expression) -> bool:
        match expression:
            case CallExpr(callee=RefExpr(fullname="builtins.sum"), args=[GeneratorExpr(left_expr=IntExpr(value=1) | NameExpr(fullname="builtins.True"))]):
                return True
            case _:
                return (part := calling(expression, _LENGTH)) is not None and built(part)

    def rebuilt(expression: Expression) -> bool:
        """Whether a comprehension iterates one named source, the index `no-rebuilt-index-in-loop` reports inside a loop."""
        match expression:
            case ListComprehension(generator=GeneratorExpr(sequences=[NameExpr() | MemberExpr()])) | SetComprehension(generator=GeneratorExpr(sequences=[NameExpr() | MemberExpr()])):
                return True
            case DictionaryComprehension(sequences=[NameExpr() | MemberExpr()]):
                return True
            case _:
                return False

    def spread(roots: tuple[Expression, ...]) -> frozenset[Expression]:
        return frozenset(descended(roots, lambda part: (part.left, part.right) if isinstance(part, OpExpr) and part.op in {"and", "or"} else ()))

    generators = tuple(found for found in nodes if isinstance(found, GeneratorExpr | DictionaryComprehension))
    tested = tuple(chain.from_iterable(found.expr if isinstance(found, IfStmt) else (found.expr,) for found in nodes if isinstance(found, IfStmt | WhileStmt)))
    negated = tuple(found.expr for found in nodes if isinstance(found, UnaryExpr) and found.op == "not")
    coerced = tuple(part for found in nodes if isinstance(found, CallExpr) and (part := calling(found, _TRUTH)) is not None)
    filtered = tuple(chain.from_iterable(chain.from_iterable(found.condlists) for found in generators))
    chosen = tuple(found.cond for found in nodes if isinstance(found, ConditionalExpr))
    truths = spread((*tested, *negated, *filtered, *chosen, *coerced))
    conditions = spread((*tested, *filtered, *chosen, *(found.expr for found in nodes if isinstance(found, AssertStmt))))
    zeroed = frozenset(found.base for found in nodes if isinstance(found, IndexExpr) and isinstance(found.index, IntExpr) and found.index.value == 0)
    first_reads = zeroed | frozenset((*negated, *tested, *(target for found in nodes if isinstance(found, AssignmentStmt) for target in found.lvalues)))
    looped = frozenset(
        chain.from_iterable(
            Collected(part, (ComparisonExpr,)).nodes
            for found in nodes
            for part in (
                (found.body, *((found.expr,) if isinstance(found, WhileStmt) else ()))
                if isinstance(found, ForStmt | WhileStmt)
                else (*chain.from_iterable(found.condlists), *found.sequences[1:], *((found.left_expr,) if isinstance(found, GeneratorExpr) else (found.key, found.value)))
                if isinstance(found, GeneratorExpr | DictionaryComprehension)
                else ()
            )
        )
    )

    def held(variable: Var) -> bool:
        """Whether a variable is read only for its first item, emptiness, or truth, and at least once for its first item."""
        reads = tuple(found for found in nodes if isinstance(found, NameExpr) and found.node is variable)
        return all(read in first_reads for read in reads) and any(read in zeroed for read in reads)

    def regexes(found: Node) -> tuple[Node, ...]:
        match found:
            case MatchStmt(subject=subject) if listed(subject):
                return (subject,)
            case AssignmentStmt(lvalues=[NameExpr(node=Var() as variable)], rvalue=value) if listed(value) and held(variable):
                return (value,)
            case CallExpr(callee=RefExpr(fullname="builtins.any"), args=[part], arg_kinds=[ArgKind.ARG_POS]) if matches(part, "finditer") is not None:
                return (found,)
            case ComparisonExpr(operators=[operator], operands=[left, right]) if (
                ((operator in {">", "!=", "==", "<="} and isinstance(right, IntExpr) and right.value == 0) or (operator in {">=", "<"} and isinstance(right, IntExpr) and right.value == 1))
                and (part := calling(left, _LENGTH)) is not None
                and listed(part)
            ):
                return (found,)
            case _:
                return (found,) if first(found, every) is not None or (isinstance(found, Expression) and found in truths and listed(found)) else ()

    def listings(found: Node) -> tuple[tuple[Node, Expression], ...]:
        match found:
            case IndexExpr(base=part, index=UnaryExpr(op="-", expr=IntExpr(value=1))) | CallExpr(callee=MemberExpr(name="pop", expr=part), args=[] | [_]) if (
                search := copied(part, searched)
            ) is not None:
                return ((found, search),)
            case AssignmentStmt(lvalues=[TupleExpr(items=[StarExpr(), _]) | ListExpr(items=[StarExpr(), _])], rvalue=part) if (search := copied(part, searched)) is not None:
                return ((found, search),)
            case ForStmt(expr=sequence, body=body, else_body=None) if (search := searched(sequence)) is not None and any(isinstance(step, ReturnStmt | BreakStmt) for step in body.body):
                return ((found, search),)
            case _:
                return () if (search := first(found, searched)) is None else ((found, search),)

    def existence(found: Node) -> tuple[Node, ...]:
        match found:
            case ComparisonExpr(operators=["in" | "not in"], operands=[_, part]) if built(part) and not (found in looped and rebuilt(part)):
                return (found,)
            case ComparisonExpr(operators=[operator], operands=[left, right]) if (
                (operator in {">", "!=", "==", "<="} and isinstance(right, IntExpr) and right.value == 0 and counted(left))
                or (operator in {">=", "<"} and isinstance(right, IntExpr) and right.value == 1 and counted(left))
                or (operator in {"<", "!=", "==", ">="} and isinstance(left, IntExpr) and left.value == 0 and counted(right))
                or (operator in {"<=", ">"} and isinstance(left, IntExpr) and left.value == 1 and counted(right))
            ) and not (calling(left, _LENGTH) is not None and operator != "<" and found in conditions):
                return (found,)
            case _:
                return (found,) if isinstance(found, Expression) and (found in tested or found in negated or found in coerced) and built(found) else ()

    errors.extend((
        *(
            ErrorCollectedSearch.from_node(found, f"`{spelled(node, found)}` collects every match to read or test one, call `search`, `match`, or `fullmatch` for one `Match` or `None`")
            for found in dict.fromkeys(chain.from_iterable(map(regexes, nodes)))
        ),
        *(
            ErrorCollectedSearch.from_node(found, f"Path taken from `{spelled(node, search)}` depends on filesystem order, build the known path directly or `match` listed results against `case [<path>]`")
            for found, search in dict.fromkeys(chain.from_iterable(map(listings, nodes)))
        ),
        *(
            ErrorCollectedSearch.from_node(
                found,
                f"`{spelled(node, found)}` builds every match to test whether one exists, call `any(<test> for <item> in <source>)`, negated for an emptiness test, with `<needle> == <item>` as `<test>` for membership",
            )
            for found in dict.fromkeys(chain.from_iterable(map(existence, nodes)))
        ),
    ))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorCollectedSearch", "check")
