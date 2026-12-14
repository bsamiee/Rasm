"""`Result` errors typed as `str`, `Exception`, or `BaseException`."""

from collections.abc import Iterable
from functools import cache
from itertools import chain
from typing import override, Self

import expression
from mypy.nodes import Decorator, FuncDef, OverloadedFuncDef, TypeAlias, TypeInfo
from mypy.types import CallableType, get_proper_type, Instance, TupleType, Type, TypeAliasType, UnionType, UnpackType

from .rules import File, Rule
from .symbols import fullname

# --- [CONSTANTS] ------------------------------------------------------------------------

_RESULTS = frozenset(map(fullname, (expression.Nothing, expression.Error)))
_REJECTED = frozenset(map(fullname, (str, Exception, BaseException)))

# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _faults(declared: TypeAlias | FuncDef | Type, /, *within: Type) -> tuple[TypeInfo, ...]:
    """Rejected types in the error a declaration states, less those an alias it names reports itself, `within` holding each type entered since that error."""
    match declared, within:
        case (
            TypeAlias(target=returned)
            | FuncDef(type=CallableType(ret_type=Instance(args=[_, _, returned])), is_coroutine=True, is_async_generator=False)
            | FuncDef(type=CallableType(ret_type=returned)),
            _,
        ):
            return _faults(returned)
        case TypeAliasType(alias=TypeAlias(target=target)) as named, ():
            owned = _faults(get_proper_type(target))
            return tuple(info for info in _faults(get_proper_type(named)) if info not in owned)
        case TypeAliasType() as named, _ if named not in within:
            return _faults(get_proper_type(named), *within, named)
        case Instance(type=info, args=[error]) as owner, () if info.fullname in _RESULTS:
            return _faults(error, owner)
        case Instance(type=info), (_, *_) if info.fullname in _REJECTED:
            return (info,)
        case (UnionType(items=parts), _) | (TupleType(items=parts) | Instance(type=TypeInfo(fullname="builtins.tuple"), args=parts), (_, *_)):
            return tuple(dict.fromkeys(chain.from_iterable(_faults(part, *within) for part in parts)))
        case UnpackType(type=part), _:
            return _faults(part, *within)
        case _:
            return ()


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorUntypedFault(Rule):
    """`Result` error typed as `str`, `Exception`, or `BaseException`, which a caller can branch on only by its text, in place of a fault type.

    Bad:

    ```
    def parsed(text: str) -> Result[int, str]: ...
    ```

    Good:

    ```
    def parsed(text: str) -> Result[int, Fault]: ...
    ```
    """

    code = 101
    categories = ("expression",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports each function and alias stating the type, a coroutine by what its awaitable returns, and each overload on its own."""
        return (
            cls.at(declaration, f"`{declaration.name}` declares `{untyped.name}` as `Result` error type, declare the package fault type")
            for _, symbol, _ in file.tree.local_definitions()
            for definition in ((*symbol.node.items, symbol.node.impl) if isinstance(symbol.node, OverloadedFuncDef) else (symbol.node,))
            for declaration in (definition.func if isinstance(definition, Decorator) else definition,)
            if isinstance(declaration, TypeAlias | FuncDef)
            for untyped in _faults(declaration)
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorUntypedFault",)
