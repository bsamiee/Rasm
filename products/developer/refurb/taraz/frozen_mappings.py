"""Read-only mapping snapshots that Python 3.15 can store as frozendict."""

from collections.abc import Mapping
from itertools import chain

from mypy.nodes import AssignmentStmt, DictExpr, DictionaryComprehension, Expression, FuncDef, NameExpr, ReturnStmt, Var
from mypy.types import CallableType, get_proper_type, Instance

from refurb_taraz.modules import Module
from refurb_taraz.rules import Form, Rule
from refurb_taraz.traversal import in_frame, walked

# --- [OPERATIONS] -----------------------------------------------------------------------


def _exposed(file: Module, found: Expression, held: Mapping[str, Expression], /) -> bool:
    """Whether a proxy of a fresh dictionary reaches readers as `Mapping` alone, through an annotated name or a function's return."""
    return isinstance(held["mapping"], DictExpr | DictionaryComprehension) and any(
        isinstance(proper := get_proper_type(declared), Instance) and proper.type.fullname in {"typing.Mapping", "collections.abc.Mapping"}
        for declared in chain(
            (
                target.node.type
                for statement in file.nodes(AssignmentStmt)
                if statement.rvalue is found
                for target in statement.lvalues
                if isinstance(target, NameExpr) and isinstance(target.node, Var)
            ),
            (
                function.type.ret_type
                for function in file.nodes(FuncDef)
                if isinstance(function.type, CallableType) and any(step.expr is found for step in walked(function.body, ReturnStmt, children=in_frame))
            ),
        )
        if declared is not None
    )


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


class ErrorLiteralMappingProxy(Rule):
    """A fresh mapping wrapped in `types.MappingProxyType` and exposed as `Mapping` can use a Python 3.15 `frozendict`.

    Bad:

    ```
    TABLE: Mapping[str, int] = MappingProxyType({"a": 1})
    ```

    Good:

    ```
    TABLE: Mapping[str, int] = frozendict({"a": 1})
    ```
    """

    code = 108
    categories = ("builtin",)
    forms = (Form("types.MappingProxyType(mapping)", "frozendict(mapping)", "Write `frozendict(<mapping>)` for the read-only Mapping", _exposed, (3, 15)),)
