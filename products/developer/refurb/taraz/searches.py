"""Regex searches collecting every match to read or test one."""

from collections.abc import Iterable
from itertools import chain
from re import findall, finditer, Pattern
from typing import override, Self

from mypy.nodes import AssignmentStmt, CallExpr, Context, Expression, MemberExpr, NameExpr

from .consumption import COPIES, firsts, populations
from .edits import Edit
from .patterns import captured
from .rules import File, Rule
from .symbols import fullname, resolved

# --- [CONSTANTS] ------------------------------------------------------------------------

_FINDALL = frozenset((fullname(findall), f"{fullname(Pattern)}.{Pattern.findall.__name__}", "regex.findall", "regex.Pattern.findall"))
_FINDITER = frozenset((fullname(finditer), f"{fullname(Pattern)}.{Pattern.finditer.__name__}", "regex.finditer", "regex.Pattern.finditer"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _collected(expression: Expression, /) -> CallExpr | None:
    """The search whose every match an expression holds: a whole copy of one, or a `findall` result."""
    source = captured(expression, *COPIES)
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
            zeroed = frozenset(held["source"] for _, held in file.matches("source[0]"))
            writes = frozenset(chain.from_iterable(found.lvalues for found in file.nodes(AssignmentStmt)))
            reads = frozenset(found for found in file.nodes(NameExpr) if found.node is target.node) - {target}
            return not zeroed.isdisjoint(reads) and writes.isdisjoint(reads) and reads <= zeroed | file.truths

        def searching(call: CallExpr) -> str | None:
            """The same call through `search`, none where the module binds no name for it or `regex` takes an option by name."""
            callee = file.text(call.callee)
            spelled = f"{callee.removesuffix(call.callee.name)}search" if isinstance(call.callee, MemberExpr) else file.spelling(f"{resolved(call.callee).partition('.')[0]}.search")
            return None if spelled is None or any(call.arg_names) else f"{spelled}{file.text(call).removeprefix(callee)}"

        def tested(site: Context, call: CallExpr, test: str) -> tuple[Edit, ...]:
            return () if (search := searching(call)) is None else (Edit.of(site, f"{search}{test}"),)

        taken = chain(
            ((found, _collected(source)) for found, source in firsts(file)),
            (
                (found.rvalue, call)
                for found, target, value in file.bindings
                if value is found.rvalue and len(found.lvalues) == 1 and isinstance(target, NameExpr) and (call := _collected(value)) is not None and first_alone(target)
            ),
        )
        counted = ((found, held, " is not None" if populated else " is None") for found, count, populated in populations(file) if (held := captured(count, "len(source)")) is not None)
        return (
            *(
                cls.at(
                    site,
                    f"`{file.line(site)}` collects every regex match, use `finditer` to stop at the first match and preserve the capture shape and no-match behavior"
                    if resolved(call.callee) in _FINDALL
                    else f"`{file.line(site)}` collects every regex match, use `search` for the first match and preserve the no-match behavior",
                )
                for site, call in taken
                if call is not None
            ),
            *(
                cls.at(site, f"`{file.line(site)}` collects every regex match, test `search` against `None` for an existence check", tested(site, call, test))
                for site, held, test in chain(counted, ((found, found, "") for found in file.truths))
                if (call := _collected(held)) is not None
            ),
        )
