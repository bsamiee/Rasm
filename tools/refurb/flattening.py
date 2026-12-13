"""Flattening through argument unpacking and nested comprehensions."""

from itertools import chain

from mypy.nodes import ArgKind, CallExpr, DictionaryComprehension, Expression, GeneratorExpr, ListComprehension, MemberExpr, MypyFile, NameExpr, RefExpr, SetComprehension, TupleExpr
from mypy.types import get_proper_type, Instance, TupleType, Type

from refurb.checks.common import extract_typeinfo, get_mypy_type
from refurb.error import Error
from refurb.settings import Settings

from ._findings import fullname, RasmError
from ._loops import Collected

# --- [CONSTANTS] ------------------------------------------------------------------------

_CHAIN = fullname(chain)
_CONTAINERS = frozenset(map(fullname, (list, tuple, dict, set, frozenset, str, bytes, range)))

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorChainFlattening(RasmError):
    """Flatten immutable rows with `chain.from_iterable` or use comprehension unpacking on Python 3.15 when it preserves the result and consumption.

    Bad:

    ```
    flat = list(chain.from_iterable(rows))
    merged = {key: value for row in rows for key, value in row.items()}
    ```

    Good:

    ```
    flat = [*row for row in rows]
    merged = {**row for row in rows}
    ```
    """

    code = 107
    categories = ("iterable",)


# --- [COMPOSITION] ----------------------------------------------------------------------


def check(node: CallExpr | MypyFile, errors: list[Error], settings: Settings) -> None:
    """Reports flattening where direct iteration preserves the carrier and evaluation boundary."""

    def collection(expression: Expression) -> bool:
        return (info := extract_typeinfo(get_mypy_type(expression))) is not None and info.fullname in _CONTAINERS

    def collections(expression: Expression) -> bool:
        match get_proper_type(found) if isinstance(found := get_mypy_type(expression), Type) else None:
            case Instance(type=info, args=[item]) if info.fullname in {"builtins.list", "builtins.tuple"}:
                return (element := extract_typeinfo(get_proper_type(item))) is not None and element.fullname in _CONTAINERS
            case _:
                return False

    def direct(generator: GeneratorExpr, *, eager: bool) -> bool:
        match generator:
            case GeneratorExpr(
                left_expr=NameExpr(node=item), indices=[NameExpr(node=row), NameExpr(node=inner)], sequences=[_, NameExpr(node=source) as part], condlists=[[], []], is_async=[False, False]
            ):
                return item is not None and item is inner and source is not None and source is row and (not eager or collection(part))
            case _:
                return False

    def suggestion(expression: Expression, wrapped: frozenset[GeneratorExpr]) -> str | None:
        match expression:
            case ListComprehension(generator=generator) if direct(generator, eager=True):
                return "[*row for row in rows]"
            case SetComprehension(generator=generator) if direct(generator, eager=True):
                return "{*row for row in rows}"
            case GeneratorExpr() if expression not in wrapped and direct(expression, eager=False):
                return "(*row for row in rows)"
            case DictionaryComprehension(
                key=NameExpr(node=key),
                value=NameExpr(node=value),
                indices=[NameExpr(node=row), TupleExpr(items=[NameExpr(node=inner_key), NameExpr(node=inner_value)])],
                sequences=[_, CallExpr(callee=MemberExpr(name="items", expr=NameExpr(node=source) as receiver), args=[])],
                condlists=[[], []],
                is_async=[False, False],
            ) if (
                key is not None
                and value is not None
                and key is not value
                and key is inner_key
                and value is inner_value
                and source is not None
                and source is row
                and (info := extract_typeinfo(get_mypy_type(receiver))) is not None
                and info.fullname == "builtins.dict"
            ):
                return "{**row for row in rows}"
            case _:
                return None

    unpacking = settings.get_python_version() >= (3, 15)
    match node:
        case CallExpr(callee=RefExpr(fullname=name), args=[rows], arg_kinds=[ArgKind.ARG_STAR]) if name == _CHAIN and (
            isinstance(get_mypy_type(rows), TupleType) or ((info := extract_typeinfo(get_mypy_type(rows))) is not None and info.fullname == "builtins.tuple")
        ):
            errors.append(ErrorChainFlattening.from_node(node, "Call `chain.from_iterable(rows)` to flatten the immutable outer tuple without expanding arguments"))
        case CallExpr(
            callee=RefExpr(fullname="builtins.list" | "builtins.set" as builder),
            args=[CallExpr(callee=MemberExpr(name="from_iterable", expr=RefExpr(fullname=name)), args=[rows], arg_kinds=[ArgKind.ARG_POS])],
            arg_kinds=[ArgKind.ARG_POS],
        ) if unpacking and name == _CHAIN and collections(rows):
            replacement = "[*row for row in rows]" if builder == "builtins.list" else "{*row for row in rows}"
            errors.append(ErrorChainFlattening.from_node(node, f"Flatten through comprehension unpacking `{replacement}`"))
        case MypyFile() if unpacking:
            comprehensions = Collected(node, (ListComprehension, SetComprehension, GeneratorExpr, DictionaryComprehension)).nodes
            wrapped = frozenset(found.generator for found in comprehensions if isinstance(found, ListComprehension | SetComprehension))
            errors.extend(
                ErrorChainFlattening.from_node(found, f"Flatten through comprehension unpacking `{replacement}`")
                for found in comprehensions
                if isinstance(found, Expression) and (replacement := suggestion(found, wrapped)) is not None
            )
        case _:
            pass


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorChainFlattening", "check")
