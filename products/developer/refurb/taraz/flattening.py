"""Flattening through argument unpacking and nested comprehensions."""

from itertools import chain

from mypy.nodes import ArgKind, CallExpr, DictionaryComprehension, Expression, GeneratorExpr, ListComprehension, MemberExpr, MypyFile, NameExpr, Node, RefExpr, SetComprehension, TupleExpr
from mypy.types import get_proper_type, Instance, TupleType, Type
from refurb.checks.common import extract_typeinfo, get_mypy_type
from refurb.error import Error
from refurb.settings import Settings

from .findings import Finding, fullname, spelled
from .traversal import Collected

# --- [CONSTANTS] ------------------------------------------------------------------------

_CHAIN = fullname(chain)
_CONTAINERS = frozenset(map(fullname, (list, tuple, dict, set, frozenset, str, bytes, range)))

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorChainFlattening(Finding):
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


def check(node: MypyFile, errors: list[Error], settings: Settings) -> None:
    """Reports flattening where direct iteration preserves the carrier and evaluation boundary."""

    def collection(expression: Expression) -> bool:
        return (info := extract_typeinfo(get_mypy_type(expression))) is not None and info.fullname in _CONTAINERS

    def collections(expression: Expression) -> bool:
        match get_proper_type(found) if isinstance(found := get_mypy_type(expression), Type) else None:
            case Instance(type=info, args=[item]) if info.fullname in {"builtins.list", "builtins.tuple"}:
                return (element := extract_typeinfo(get_proper_type(item))) is not None and element.fullname in _CONTAINERS
            case _:
                return False

    def direct(generator: GeneratorExpr, *, eager: bool) -> tuple[NameExpr, Expression] | None:
        match generator:
            case GeneratorExpr(
                left_expr=NameExpr(node=item),
                indices=[NameExpr(node=row) as target, NameExpr(node=inner)],
                sequences=[outer, NameExpr(node=source) as part],
                condlists=[[], []],
                is_async=[False, False],
            ) if item is not None and item is inner and source is not None and source is row and (not eager or collection(part)):
                return target, outer
            case _:
                return None

    def unpacked(outer: Expression, target: str, opening: str, closing: str, /, *, mapping: bool = False) -> str:
        source = spelled(node, outer, multiline=True)
        iterable = f"({source})" if isinstance(outer, TupleExpr) or outer.end_line != outer.line else source
        return f"{opening}{'**' if mapping else '*'}{target} for {target} in {iterable}{closing}"

    unpacking = settings.get_python_version() >= (3, 15)
    candidates = Collected(node, (CallExpr, ListComprehension, SetComprehension, DictionaryComprehension, GeneratorExpr) if unpacking else (CallExpr,)).nodes
    wrapped = frozenset(found.generator for found in candidates if isinstance(found, ListComprehension | SetComprehension))

    def suggestion(found: Node) -> str | None:
        match found:
            case CallExpr(callee=RefExpr(fullname=name) as callee, args=[rows], arg_kinds=[ArgKind.ARG_STAR]) if name == _CHAIN and (
                isinstance(get_mypy_type(rows), TupleType) or ((info := extract_typeinfo(get_mypy_type(rows))) is not None and info.fullname == "builtins.tuple")
            ):
                call = f"{spelled(node, callee, multiline=True)}.from_iterable({spelled(node, rows, multiline=True)})"
                return f"Call `{call}` to flatten the immutable outer tuple without expanding arguments"
            case CallExpr(
                callee=RefExpr(fullname="builtins.list" | "builtins.set" as builder),
                args=[CallExpr(callee=MemberExpr(name="from_iterable", expr=RefExpr(fullname=name)), args=[rows], arg_kinds=[ArgKind.ARG_POS])],
                arg_kinds=[ArgKind.ARG_POS],
            ) if unpacking and name == _CHAIN and collections(rows):
                opening, closing = ("[", "]") if builder == "builtins.list" else ("{", "}")
                replacement = unpacked(rows, "row", opening, closing)
            case ListComprehension(generator=generator) | SetComprehension(generator=generator) if (source := direct(generator, eager=True)) is not None:
                target, outer = source
                opening, closing = ("[", "]") if isinstance(found, ListComprehension) else ("{", "}")
                replacement = unpacked(outer, target.name, opening, closing)
            case GeneratorExpr() if found not in wrapped and (source := direct(found, eager=False)) is not None:
                target, outer = source
                replacement = unpacked(outer, target.name, "(", ")")
            case DictionaryComprehension(
                key=NameExpr(node=key),
                value=NameExpr(node=value),
                indices=[NameExpr(node=row) as target, TupleExpr(items=[NameExpr(node=inner_key), NameExpr(node=inner_value)])],
                sequences=[outer, CallExpr(callee=MemberExpr(name="items", expr=NameExpr(node=source_var) as receiver), args=[])],
                condlists=[[], []],
                is_async=[False, False],
            ) if (
                key is not None
                and value is not None
                and key is not value
                and key is inner_key
                and value is inner_value
                and source_var is not None
                and source_var is row
                and (info := extract_typeinfo(get_mypy_type(receiver))) is not None
                and info.fullname == "builtins.dict"
            ):
                replacement = unpacked(outer, target.name, "{", "}", mapping=True)
            case _:
                return None

        return f"Flatten through comprehension unpacking `{replacement}`"

    errors.extend(ErrorChainFlattening.from_node(found, message) for found in candidates if (message := suggestion(found)) is not None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorChainFlattening", "check")
