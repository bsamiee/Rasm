"""Source edits findings carry, spliced so that each keeps the parse of the code around it and leaves no import unread."""

import ast
from collections.abc import Iterable, Mapping
from functools import cached_property, reduce
from io import StringIO
from itertools import accumulate, chain, pairwise
import re
from typing import Self

from expression.extra.result import catch
import msgspec
from mypy.nodes import Context

# --- [TYPES] ----------------------------------------------------------------------------


class Edit(msgspec.Struct, frozen=True):
    """Text in place of a node's span, or the removal of the innermost statement, argument, or item holding the node where the text is empty."""

    start: tuple[int, int]
    end: tuple[int, int]
    text: str

    @classmethod
    def of(cls, node: Context, text: str = "", /) -> Self:
        """Edit over a node's whole span."""
        return cls((node.line, node.column), (node.end_line or node.line, node.end_column or node.column), text)


class Source(msgspec.Struct, frozen=True, dict=True):
    """File text addressed by mypy's lines and columns."""

    text: str

    @cached_property
    def lines(self) -> tuple[str, ...]:
        """Source lines with their original endings."""
        return tuple(StringIO(self.text, newline=""))

    @cached_property
    def _starts(self) -> tuple[int, ...]:
        return tuple(accumulate(map(len, self.lines), initial=0))

    @cached_property
    def tree(self) -> ast.Module:
        """Syntax tree of the text."""
        return ast.parse(self.text)

    @cached_property
    def _spans(self) -> frozenset[tuple[int, int]]:
        return frozenset(self.span(node) for node in ast.walk(self.tree) if isinstance(node, ast.expr | ast.stmt | ast.pattern))

    def covered(self, edit: Edit, /) -> tuple[int, int]:
        """Offsets of the smallest syntax node around an edit, as a typed node's span leaves out the parentheses of its first and last operands."""
        start, end = self.offset(*edit.start), self.offset(*edit.end)
        return (
            (start, end)
            if (start, end) in self._spans
            else min(((first, last) for first, last in self._spans if first <= start and end <= last), key=lambda span: span[1] - span[0], default=(start, end))
        )

    def offset(self, line: int, column: int, /) -> int:
        """Offset of a line and column."""
        return self._starts[line - 1] + column

    def span(self, node: ast.expr | ast.stmt | ast.pattern | ast.keyword | ast.alias, /) -> tuple[int, int]:
        """Character offsets of a parsed node from its first decorator, converting AST byte columns."""

        def character(line: int, column: int, /) -> int:
            return self.offset(line, len(self.lines[line - 1].encode()[:column].decode()))

        first = min((node, *getattr(node, "decorator_list", ())), key=lambda part: part.lineno)
        return character(first.lineno, first.col_offset) - (first is not node), character(node.end_lineno or node.lineno, node.end_col_offset or 0)


class _Part(msgspec.Struct, frozen=True, order=True):
    start: int
    end: int
    text: str = ""


# --- [OPERATIONS] -----------------------------------------------------------------------


def _shape(source: str, /) -> str | None:
    return catch(ast.parse, exception=SyntaxError)(source).map(ast.dump).default_value(None)


def _spliced(source: str, parts: Iterable[_Part], /) -> str:
    ordered = sorted(parts)
    ends = (0, *(part.end for part in ordered))
    return "".join((*chain.from_iterable((source[end : part.start], part.text) for end, part in zip(ends, ordered)), source[ends[-1] :]))


def _fitted(source: str, start: int, end: int, text: str, /) -> _Part:
    """The text a span takes: parenthesized where bare text would regroup with its neighbors, and bare where the call around it supplies the parentheses."""
    enclosed = source[start - 1 : start] + source[end : end + 1] == text[:1] + text[-1:] == "()"
    *parts, wrapped = (_Part(start, end, part) for part in (*((text[1:-1],) if enclosed else ()), text, f"({text})"))
    shape = _shape(_spliced(source, (wrapped,)))
    return next((part for part in (*parts, wrapped) if shape is not None and _shape(_spliced(source, (part,))) == shape), parts[-1])


def dotted(node: ast.AST, /, *, context: type[ast.expr_context] = ast.expr_context) -> str:
    """Names a bare reference or attribute path in the requested syntax context."""
    match node:
        case ast.Name(id=name, ctx=held) if isinstance(held, context):
            return name
        case ast.Attribute(value=owner, attr=name, ctx=held) if isinstance(held, context) and (head := dotted(owner, context=context)):
            return f"{head}.{name}"
        case _:
            return ""


def rendered(template: str, values: Mapping[str, str], /) -> str:
    """Substitutes syntax nodes for captures and qualified declarations."""

    def parts(node: ast.AST) -> Iterable[_Part]:
        match node:
            case ast.Name() | ast.Attribute() if (name := dotted(node)) and name in values:
                return (_fitted(template, *source.span(node), values[name]),)
            case _:
                return chain.from_iterable(map(parts, ast.iter_child_nodes(node)))

    source = Source(template)
    return _spliced(template, parts(source.tree))


def _removed(source: Source, start: int, end: int, /) -> _Part:
    """The innermost statement, argument, item, or imported name holding a span, with its separator or the lines and leading comment it owns."""

    def groups(node: ast.AST) -> Iterable[tuple[ast.expr | ast.stmt | ast.keyword | ast.alias, ...]]:
        match node:
            case ast.Call(args=args, keywords=keywords):
                return (tuple(sorted((*args, *keywords), key=source.span)),)
            case ast.List(elts=items) | ast.Tuple(elts=items) | ast.Import(names=[_, _, *_] as items) | ast.ImportFrom(names=[_, _, *_] as items):
                return (tuple(items),)
            case _:
                return (tuple(body) for _, body in ast.iter_fields(node) if isinstance(body, list) and body and isinstance(body[0], ast.stmt))

    text = source.text
    _, node, items, index = min(
        (
            (last - first, node, items, index)
            for node in ast.walk(source.tree)
            for items in groups(node)
            for index, (first, last) in enumerate(map(source.span, items))
            if first <= start and end <= last
        ),
        key=lambda found: found[0],
    )
    first, last = source.span(items[index])
    match node, items:
        case ast.Tuple(), [_, _]:
            kept = slice(*source.span(items[1 - index]))
            return _Part(*source.span(node), f"({text[kept]},)")
        case ast.Tuple(), [_]:
            return _Part(*source.span(node), "()")
        case _, [ast.stmt()] if not isinstance(node, ast.Module):
            return _Part(first, last, "pass")
        case _ if (lines := re.compile(r"(?:^[ \t]*#.*\n)*^[ \t]*\Z", re.MULTILINE).search(text, 0, first)) and (
            rest := re.compile(r"[ \t]*(?:#.*)?(?:\r?\n\s*^|\Z)" if isinstance(items[0], ast.stmt) else r"[ \t]*(?:(?:,[ \t]*)?(?:#.*)?\r?\n|(?=[)\]]))", re.MULTILINE).match(text, last)
        ):
            return _Part(lines.start(), rest.end())
        case _ if index:
            return _Part(text.rindex(";" if isinstance(items[0], ast.stmt) else ",", source.span(items[index - 1])[1], first), last)
        case _, [_, following, *_]:
            return _Part(first, source.span(following)[0])
        case _:
            return _Part(first, len(text) - len(text[last:].lstrip().removeprefix(",")))


def _merged(text: str, changes: Iterable[Iterable[_Part]], /) -> tuple[_Part, ...]:
    """Parts of every change that overlaps none before it and leaves a program that compiles."""

    def extended(held: tuple[_Part, ...], change: Iterable[_Part]) -> tuple[_Part, ...]:
        parts = tuple(sorted((*held, *change)))
        disjoint = all(before.end <= after.start for before, after in pairwise(parts))
        return parts if disjoint and catch(compile, exception=SyntaxError)(_spliced(text, parts), "<edited>", "exec", dont_inherit=True).is_ok() else held

    return reduce(extended, changes, ())


def applied(text: str, changes: Iterable[tuple[Edit, ...]], /) -> str:
    """Source after each change whose edits all fit, less the imports only replaced code read, and less changes reaching a line of non-ASCII text, whose columns mypy's native parser counts short."""
    source = Source(text)

    def part(edit: Edit) -> _Part:
        start, end = source.covered(edit)
        return _fitted(text, start, end, edit.text) if edit.text else _removed(source, start, end)

    parts = _merged(text, (map(part, change) for change in changes if all(source.lines[line - 1].isascii() for edit in change for line, _ in (edit.start, edit.end))))
    edited = Source(_spliced(text, parts))
    names = tuple((node.id, *source.span(node)) for node in ast.walk(source.tree) if isinstance(node, ast.Name))
    dropped = {name for name, start, end in names for part in parts if part.start <= start and end <= part.end}
    nodes = tuple(ast.walk(edited.tree))
    read = {node.id for node in nodes if isinstance(node, ast.Name)} | set(
        chain.from_iterable(re.findall(r"\w+", node.value) for node in nodes if isinstance(node, ast.Constant) and isinstance(node.value, str))
    )
    unread = (
        (_removed(edited, *edited.span(alias)),)
        for node in nodes
        if isinstance(node, ast.Import | ast.ImportFrom)
        for alias in node.names
        if (alias.asname or alias.name).partition(".")[0] in dropped - read
    )
    return _spliced(edited.text, _merged(edited.text, unread))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("Edit", "Source", "applied", "dotted", "rendered")
