"""Regex searches collecting every match to read or test one."""

from collections.abc import Iterable
from itertools import starmap
from re import findall, finditer, Pattern
from typing import override, Self

from mypy.nodes import AssignmentStmt, CallExpr, ComparisonExpr, Context, Expression, IndexExpr, IntExpr, MemberExpr, NameExpr, Var

from .consumption import argument, copied, firsts, population
from .edits import Edit
from .rules import File, Rule
from .symbols import fullname, resolved

# --- [CONSTANTS] ------------------------------------------------------------------------

_FINDALL = frozenset((fullname(findall), f"{fullname(Pattern)}.{Pattern.findall.__name__}", "regex.findall", "regex.Pattern.findall"))
_FINDITER = frozenset((fullname(finditer), f"{fullname(Pattern)}.{Pattern.finditer.__name__}", "regex.finditer", "regex.Pattern.finditer"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _collected(expression: Expression, /) -> CallExpr | None:
    """The search whose every match an expression holds: a whole copy of one, or a `findall` result."""
    source = copied(expression)
    match source or expression:
        case CallExpr() as call if resolved(call.callee) in (_FINDALL if source is None else _FINDALL | _FINDITER):
            return call
        case _:
            return None


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorCollectedSearch(Rule):
    """Regex search collecting every match to read the first or test that one exists.

    Bad:

    ```
    present = bool(re.findall(pattern, text))
    first = re.findall(pattern, text)[0]
    ```

    Good:

    ```
    present = re.search(pattern, text) is not None
    first = next(re.finditer(pattern, text))
    ```
    """

    code = 111
    categories = ("iterable",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports each match list read for its first item, held in a name read for that and its truth alone, tested for truth, or counted against zero or one."""

        def first_alone(target: NameExpr) -> bool:
            """Whether a variable's reads take its first item or its truth, the first item at least once."""
            zeroed = frozenset(found.base for found in file.nodes(IndexExpr) if isinstance(found.index, IntExpr) and found.index.value == 0)
            writes = frozenset(written for found in file.nodes(AssignmentStmt) for written in found.lvalues)
            reads = tuple(found for found in file.nodes(NameExpr) if found.node is target.node and found is not target)
            return any(read in zeroed for read in reads) and all(read not in writes and (read in zeroed or read in file.truths) for read in reads)

        def searching(call: CallExpr) -> str | None:
            """The same call through `search`, none where the module binds no name for it or `regex` takes an option by name."""
            callee = file.text(call.callee)
            spelled = f"{callee.removesuffix(call.callee.name)}search" if isinstance(call.callee, MemberExpr) else file.spelling(f"{resolved(call.callee).partition('.')[0]}.search")
            return None if spelled is None or any(call.arg_names) else f"{spelled}{file.text(call).removeprefix(callee)}"

        def tested(site: Context, call: CallExpr, test: str) -> Self:
            search = searching(call)
            return cls.at(site, f"`{file.line(site)}` collects every regex match, test `search` against `None` for an existence check", () if search is None else (Edit.of(site, f"{search}{test}"),))

        firsts_ = (
            *((found, call) for found, source in firsts(file) if (call := _collected(source)) is not None),
            *(
                (found.rvalue, call)
                for found in file.nodes(AssignmentStmt)
                for target in found.lvalues
                if len(found.lvalues) == 1 and isinstance(target, NameExpr) and isinstance(target.node, Var) and (call := _collected(found.rvalue)) is not None and first_alone(target)
            ),
        )
        counted = (
            (found, call, " is not None" if populated else " is None")
            for found in file.nodes(ComparisonExpr)
            for count, populated in filter(None, (population(found),))
            if (held := argument(count, ("builtins.len",))) is not None and (call := _collected(held)) is not None
        )
        return (
            *(
                cls.at(
                    site,
                    f"`{file.line(site)}` collects every regex match, use `finditer` to stop at the first match and preserve the capture shape and no-match behavior"
                    if resolved(call.callee) in _FINDALL
                    else f"`{file.line(site)}` collects every regex match, use `search` for the first match and preserve the no-match behavior",
                )
                for site, call in firsts_
            ),
            *starmap(tested, counted),
            *(tested(found, call, "") for found in file.truths if (call := _collected(found)) is not None),
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorCollectedSearch",)
