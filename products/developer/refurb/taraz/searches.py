"""Searches that collect every result to read or test one: regex match lists, filesystem listings read for one entry, and collections built to test whether any item exists."""

from collections.abc import Callable
from glob import glob, iglob
from itertools import chain, filterfalse
import pathlib
from pathlib import Path
from re import findall, finditer, Pattern

from mypy.nodes import (
    ArgKind,
    AssertStmt,
    AssignmentStmt,
    BreakStmt,
    BytesExpr,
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

from .findings import called, Finding, fullname, spelled
from .traversal import Collected, descended

# --- [CONSTANTS] ------------------------------------------------------------------------

_COPIES = frozenset(map(fullname, (list, tuple)))
_ITERATORS = frozenset((fullname(iter),))
_INDEXES = frozenset(map(fullname, (list, tuple, set, frozenset, dict, sorted)))
_LAZY = frozenset((fullname(filter), "builtins.map", fullname(filterfalse)))
_LENGTH = frozenset((fullname(len),))
_TRUTH = frozenset((fullname(bool),))
_FINDALL = frozenset((fullname(findall), f"{fullname(Pattern)}.{Pattern.findall.__name__}", "regex.findall", "regex.Pattern.findall"))
_FINDITER = frozenset((fullname(finditer), f"{fullname(Pattern)}.{Pattern.finditer.__name__}", "regex.finditer", "regex.Pattern.finditer"))
_MATCHERS = _FINDALL | _FINDITER
_PATH_GLOB = f"{pathlib.__name__}.{Path.glob.__qualname__}"
_LITERAL_PATTERNS = frozenset((_PATH_GLOB, fullname(glob), fullname(iglob)))
_LISTINGS = _LITERAL_PATTERNS | frozenset((f"{pathlib.__name__}.{Path.rglob.__qualname__}", f"{pathlib.__name__}.{Path.iterdir.__qualname__}", "os.listdir", "os.scandir"))
_WILDCARDS = frozenset("*?[")
_ZERO = frozenset((">", "!=", "==", "<="))
_ONE = frozenset((">=", "<"))
_REVERSE = {">": "<", "<": ">", ">=": "<=", "<=": ">="}

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorCollectedSearch(Finding):
    """Search collecting every result to read or test one, in place of the call returning one result or the test stopping at the first.

    Bad:

    ```
    present = bool(re.findall(pattern, text))
    entry = next(folder.glob("*.log"))
    if [row for row in rows if row.failed]:
        ...
    ```

    Good:

    ```
    present = re.search(pattern, text) is not None
    entry = folder / log_name
    if any(row.failed for row in rows):
        ...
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
            ListComprehension,
            NameExpr,
            SetComprehension,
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
        match found:
            case CallExpr(callee=RefExpr(fullname="builtins.next"), args=[part, *_]):
                return source(part) if (iterated := calling(part, _ITERATORS)) is None else source(iterated)
            case IndexExpr(base=part, index=IntExpr(value=0)) | CallExpr(callee=MemberExpr(name="pop", expr=part), args=[IntExpr(value=0)]):
                return source(part)
            case _:
                return None

    def match_call(expression: Expression, owners: frozenset[str]) -> Expression | None:
        return expression if isinstance(expression, CallExpr) and called(expression.callee) in owners else None

    def materialized(expression: Expression) -> Expression | None:
        match expression:
            case ListExpr(items=[StarExpr(expr=part)]) | TupleExpr(items=[StarExpr(expr=part)]):
                return match_call(part, _MATCHERS)
            case _:
                return match_call(part, _MATCHERS) if (part := calling(expression, _COPIES)) is not None else match_call(expression, _FINDALL)

    def query(expression: Expression) -> Expression | None:
        match expression:
            case CallExpr(args=args, arg_names=names, callee=callee) if (owner := called(callee)) in _LISTINGS:
                literal = next((arg for name, arg in zip(names, args) if name in {None, "pattern", "pathname"}), None)
                singleton = (
                    owner in _LITERAL_PATTERNS
                    and isinstance(literal, StrExpr | BytesExpr)
                    and _WILDCARDS.isdisjoint(literal.value)
                    and (owner != _PATH_GLOB or all(isinstance(arg, NameExpr) and arg.fullname == "builtins.True" for name, arg in zip(names, args) if name == "case_sensitive"))
                )
                return None if singleton else expression
            case _:
                return None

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
        return (
            isinstance(expression, ListComprehension | SetComprehension | DictionaryComprehension)
            or isinstance(part, GeneratorExpr)
            or (isinstance(part, CallExpr) and isinstance(part.callee, RefExpr) and part.callee.fullname in _LAZY)
        )

    def counted(expression: Expression) -> bool:
        match expression:
            case CallExpr(callee=RefExpr(fullname="builtins.sum"), args=[GeneratorExpr(left_expr=IntExpr(value=1) | NameExpr(fullname="builtins.True"))]):
                return True
            case _:
                return (part := calling(expression, _LENGTH)) is not None and built(part)

    def population(found: Node) -> Expression | None:
        """A nonnegative count compared with zero or one to decide whether it is empty."""
        match found:
            case ComparisonExpr(operators=[operator], operands=[source, IntExpr(value=value)]) if (value == 0 and operator in _ZERO) or (value == 1 and operator in _ONE):
                return source
            case ComparisonExpr(operators=[operator], operands=[IntExpr(value=value), source]) if (value == 0 and _REVERSE.get(operator, operator) in _ZERO) or (
                value == 1 and _REVERSE.get(operator, operator) in _ONE
            ):
                return source
            case _:
                return None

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
    truths = spread((*tested, *negated, *filtered, *chosen, *coerced, *(found.expr for found in nodes if isinstance(found, AssertStmt))))
    zeroed = frozenset(found.base for found in nodes if isinstance(found, IndexExpr) and isinstance(found.index, IntExpr) and found.index.value == 0)
    writes = frozenset(target for found in nodes if isinstance(found, AssignmentStmt) for target in found.lvalues)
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
            if part is not None
        )
    )

    def held(target: NameExpr, variable: Var) -> bool:
        reads = tuple(found for found in nodes if isinstance(found, NameExpr) and found.node is variable and found is not target)
        return any(read in zeroed for read in reads) and all(read not in writes and (read in zeroed or read in truths) for read in reads)

    def regexes(found: Node) -> tuple[tuple[Node, str], ...]:
        def selected(site: Node, source: Expression) -> tuple[tuple[Node, str], ...]:
            return ((
                site,
                "use `finditer` to stop at the first match and preserve the capture shape and no-match behavior"
                if match_call(source, _FINDALL) is not None
                else "use `search` for the first match and preserve the no-match behavior",
            ),)

        first_match = first(found, materialized)
        match found, first_match:
            case AssignmentStmt(lvalues=[NameExpr(node=Var() as variable) as target], rvalue=value), _ if (source := materialized(value)) is not None and held(target, variable):
                return selected(value, source)
            case _, Expression() as source:
                return selected(found, source)
            case _, _ if (count := population(found)) is not None and (part := calling(count, _LENGTH)) is not None and materialized(part) is not None:
                return ((found, "test `search` against `None` for an existence check"),)
            case Expression(), _ if found in truths and materialized(found) is not None:
                return ((found, "test `search` against `None` for an existence check"),)
            case _:
                return ()

    def listings(found: Node) -> tuple[tuple[Node, Expression], ...]:
        match found:
            case IndexExpr(base=part, index=IntExpr() | UnaryExpr(op="-", expr=IntExpr())) | CallExpr(callee=MemberExpr(name="pop", expr=part), args=[] | [_]) if (
                search := copied(part, searched)
            ) is not None:
                return ((found, search),)
            case AssignmentStmt(lvalues=[TupleExpr(items=[StarExpr(), _]) | ListExpr(items=[StarExpr(), _])], rvalue=part) if (search := copied(part, searched)) is not None:
                return ((found, search),)
            case ForStmt(expr=sequence, body=body, else_body=None) if (search := searched(sequence)) is not None and any(isinstance(step, ReturnStmt | BreakStmt) for step in body.body):
                return ((found, search),)
            case _:
                return () if (search := first(found, lambda part: copied(part, searched))) is None else ((found, search),)

    def existence(found: Node) -> tuple[Node, ...]:
        match found:
            case ComparisonExpr(operators=["in" | "not in"], operands=[_, part]) if built(part) and not (found in looped and rebuilt(part)):
                return (found,)
            case ComparisonExpr() if (count := population(found)) is not None and counted(count):
                return (found,)
            case _:
                return (found,) if isinstance(found, Expression) and found in truths and built(found) and materialized(found) is None else ()

    errors.extend((
        *(
            ErrorCollectedSearch.from_node(found, f"`{spelled(node, found)}` collects every regex match, {advice}")
            for found, advice in dict.fromkeys(chain.from_iterable(map(regexes, nodes)))
        ),
        *(
            ErrorCollectedSearch.from_node(
                found, f"Path taken from `{spelled(node, search)}` depends on filesystem order, build the known path directly or `match` listed results against `case [<path>]`"
            )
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
