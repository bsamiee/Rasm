"""Rules stating a defect, its message, and its rewrite once, over one shared analysis of each checked file."""

import ast
from collections import Counter
from collections.abc import Callable, Collection, Iterable, Iterator, Mapping
from dataclasses import dataclass
from functools import cached_property, lru_cache
from itertools import chain, groupby
from pathlib import Path
import sys
from typing import ClassVar, override, Self

import msgspec
from mypy.nodes import (
    AssertStmt,
    AssignmentExpr,
    AssignmentStmt,
    CallExpr,
    ClassDef,
    CLASSDEF_NO_INFO,
    ConditionalExpr,
    Context,
    DelStmt,
    DictionaryComprehension,
    Expression,
    ForStmt,
    GDEF,
    GeneratorExpr,
    IfStmt,
    ListComprehension,
    ListExpr,
    MemberExpr,
    MypyFile,
    NameExpr,
    Node,
    OperatorAssignmentStmt,
    OpExpr,
    RefExpr,
    SetComprehension,
    StrExpr,
    SymbolNode,
    TryStmt,
    TupleExpr,
    UnaryExpr,
    WhileStmt,
    WithStmt,
)
from mypy.patterns import AsPattern, MappingPattern, StarredPattern
from refurb.error import Error
from refurb.settings import Settings
import refurb.types

from .edits import Edit, rendered, Source
from .patterns import matched, pattern, symbol
from .project import Project, project
from .symbols import resolved
from .traversal import descended, evaluated, paired, walked

# --- [CONSTANTS] ------------------------------------------------------------------------

COPIES = ("list(source)", "tuple(source)", "[*source]", "(*source,)")

# --- [MODELS] ---------------------------------------------------------------------------


class File(msgspec.Struct, frozen=True, eq=False, dict=True):
    """One checked module, with the analysis rules share computed at its first read."""

    tree: MypyFile
    version: tuple[int, int]
    roots: tuple[str, ...]
    options: tuple[str, ...]

    @cached_property
    def source(self) -> Source:
        """Text the module was checked from."""
        return Source.of(Path(self.tree.path).read_text(encoding="utf-8", newline=""))

    @cached_property
    def project(self) -> Project:
        """Reads across every file of the run."""
        return project(refurb.types.BUILTINS_MYPY_FILE, tuple(Path(root).resolve() for root in self.roots), self.options)

    @cached_property
    def _kinds(self) -> Mapping[type, tuple[Node, ...]]:
        """Nodes by kind, less classes of unreachable code, which mypy leaves without members or bases."""
        resolvable = (node for node in walked(self.tree, Node) if not (isinstance(node, ClassDef) and node.info is CLASSDEF_NO_INFO))
        return {kind: tuple(group) for kind, group in groupby(sorted(resolvable, key=lambda node: type(node).__name__), key=type)}

    @cached_property
    def _calls(self) -> Mapping[str, tuple[CallExpr, ...]]:
        def name(call: CallExpr) -> str:
            return (call.callee.fullname or call.callee.name).rpartition(".")[2] if isinstance(call.callee, NameExpr | MemberExpr) else ""

        return {key: tuple(group) for key, group in groupby(sorted(self.nodes(CallExpr), key=name), key=name)}

    @cached_property
    def deferred(self) -> bool:
        """Whether the module evaluates annotations at their first read alone, as Python 3.14 and the `annotations` future do."""
        return self.version >= (3, 14) or self.tree.is_future_flag_set("annotations")

    @cached_property
    def outer(self) -> frozenset[Node]:
        """Nodes importing the module evaluates, outside every function body."""
        return frozenset(evaluated(self.tree, Node))

    @cached_property
    def bindings(self) -> tuple[tuple[AssignmentStmt, Expression, Expression | None], ...]:
        """Targets assignment statements bind, each with the value it takes where the source spells one."""
        return tuple((found, target, value) for found in self.nodes(AssignmentStmt) for written in found.lvalues for target, value in paired(written, found.rvalue))

    @cached_property
    def written(self) -> Counter[SymbolNode | None]:
        """Bindings of each declaration across every statement, clause, and pattern writing a name or member."""
        return Counter(
            part.node
            for target in (
                *(target for found in self.nodes(AssignmentStmt) for target in found.lvalues),
                *(target for found in self.nodes(TryStmt) for target in found.vars),
                *(target for found in self.nodes(WithStmt) for target in found.target),
                *(found.target for found in self.nodes(AssignmentExpr)),
                *(found.expr for found in self.nodes(DelStmt)),
                *(found.index for found in self.nodes(ForStmt)),
                *(found.lvalue for found in self.nodes(OperatorAssignmentStmt)),
                *(found.name for found in self.nodes(AsPattern)),
                *(found.rest for found in self.nodes(MappingPattern)),
                *(found.capture for found in self.nodes(StarredPattern)),
            )
            if target is not None
            for part, _ in paired(target, None)
            if isinstance(part, RefExpr)
        )

    @cached_property
    def exports(self) -> tuple[StrExpr, ...]:
        """Items the module's `__all__` lists, through assignment or extension."""
        return tuple(
            item
            for target, value in chain(
                ((found.lvalues[0], found.rvalue) for found in self.nodes(AssignmentStmt) if len(found.lvalues) == 1), ((found.lvalue, found.rvalue) for found in self.nodes(OperatorAssignmentStmt))
            )
            if isinstance(target, NameExpr) and target.kind == GDEF and target.name == "__all__" and isinstance(value, ListExpr | TupleExpr)
            for item in value.items
            if isinstance(item, StrExpr)
        )

    @cached_property
    def reexports(self) -> frozenset[StrExpr]:
        """Exported items naming an imported module or a declaration whose fullname lies outside the module."""
        return frozenset(
            item
            for item in self.exports
            if (symbol := self.tree.names.get(item.value)) is not None
            and symbol.node is not None
            and (isinstance(symbol.node, MypyFile) or symbol.node.fullname != f"{self.tree.fullname}.{item.value}")
        )

    @cached_property
    def generators(self) -> tuple[GeneratorExpr, ...]:
        """Generators no list or set comprehension holds."""
        held = frozenset(found.generator for found in self.nodes(ListComprehension, SetComprehension))
        return tuple(found for found in self.nodes(GeneratorExpr) if found not in held)

    @cached_property
    def truths(self) -> frozenset[Expression]:
        """Expressions read for their truth alone, through `and` and `or`."""
        return frozenset(
            descended(
                (
                    *chain.from_iterable(found.expr for found in self.nodes(IfStmt)),
                    *(found.expr for found in self.nodes(WhileStmt, AssertStmt)),
                    *(found.expr for found in self.nodes(UnaryExpr) if found.op == "not"),
                    *(found.cond for found in self.nodes(ConditionalExpr)),
                    *chain.from_iterable(chain.from_iterable(found.condlists) for found in self.nodes(GeneratorExpr, DictionaryComprehension)),
                    *(call.args[0] for _, call in self.calls(("builtins.bool",)) if len(call.args) == 1 and call.arg_kinds[0].is_positional()),
                ),
                lambda part: (part.left, part.right) if isinstance(part, OpExpr) and part.op in {"and", "or"} else (),
            )
        )

    @cached_property
    def firsts(self) -> tuple[tuple[Expression, Expression], ...]:
        """Reads of a collection's first item, each with the collection."""
        return tuple((found, held["source"]) for found, held in self.matches("next(iter(source))", "next(iter(source), other)", "next(source)", "next(source, other)", "source[0]", "source.pop(0)"))

    @cached_property
    def populations(self) -> tuple[tuple[Expression, Expression, bool], ...]:
        """Comparisons of a count against zero or one, each with the count and whether it holds for a populated collection."""
        return (
            *((found, held["count"], True) for found, held in self.matches("count > 0", "count != 0", "count >= 1", "0 < count", "0 != count", "1 <= count")),
            *((found, held["count"], False) for found, held in self.matches("count == 0", "count <= 0", "count < 1", "0 == count", "0 >= count", "1 > count")),
        )

    def nodes[N: Node](self, *kinds: type[N]) -> tuple[N, ...]:
        """Nodes of exactly the given kinds."""
        return tuple(found for kind in kinds for found in self._kinds.get(kind, ()) if isinstance(found, kind))

    def named(self, name: str, /) -> tuple[CallExpr, ...]:
        """Calls whose callee ends in a name."""
        return self._calls.get(name, ())

    def calls(self, owners: Collection[str], /) -> tuple[tuple[str, CallExpr], ...]:
        """Calls reaching one of the named declarations, resolving only calls that end in its name."""
        return tuple((owner, call) for name in dict.fromkeys(owner.rpartition(".")[2] for owner in owners) for call in self.named(name) if (owner := resolved(call.callee)) in owners)

    def matches(self, *forms: str) -> Iterator[tuple[Expression, Mapping[str, Expression]]]:
        """Expressions each form matches with their captures, read from the index of the form's root."""

        def candidates(root: Expression) -> Iterable[Expression]:
            match root:
                case CallExpr(callee=callee) if name := symbol(callee):
                    return (call for _, call in self.calls((name,)))
                case CallExpr(callee=MemberExpr(name=name)):
                    return self.named(name)
                case GeneratorExpr():
                    return self.generators
                case _:
                    return self.nodes(type(root))

        return ((found, held) for form in map(pattern, forms) for found in candidates(form) if (held := matched(form, found)) is not None)

    def text(self, node: Context, /) -> str:
        """Whole source a node covers."""
        return self.source.text[slice(*self.source.covered(Edit.of(node)))]

    def line(self, node: Context, /) -> str:
        """Source a node covers on its first line."""
        return self.text(node).partition("\n")[0].rstrip()

    def spelling(self, name: str, /) -> str | None:
        """Name this module binds a declaration to."""
        return next((spelled for spelled, symbol in self.tree.names.items() if symbol.fullname == name), None)

    def inlined(self, declaration: Context, node: SymbolNode, text: str, /) -> tuple[Edit, ...]:
        """Edits replacing every read of a private module binding with a text and deleting it, none where another file, a string, or source the typed tree leaves out reads it, or a read's scope binds a name of the text to another value."""
        scope, _, name = node.fullname.rpartition(".")
        reads = tuple(found for found in self.nodes(NameExpr) if found.node is node and not found.is_new_def and self.text(found) == name)
        spelled = frozenset(part.id for part in ast.walk(ast.parse(f"({text})", mode="eval")) if isinstance(part, ast.Name))
        return (
            (*(Edit.of(read, text) for read in reads), Edit.of(declaration))
            if reads
            and name.startswith("_")
            and (scope, name) not in self.project.imported
            and name not in self.project.spelled
            and self.project.loads.get((scope, name), 0) == len(reads)
            and all(
                found.fullname.startswith("builtins.") or ((symbol := self.tree.names.get(found.name)) is not None and symbol.node is found.node)
                for found in self.nodes(NameExpr)
                if found.name in spelled
            )
            else ()
        )


class Form(msgspec.Struct, frozen=True):
    """One expression replaced by another, both in Python: a name the first leaves unbound captures any expression, and a builtin or a dotted standard library name is the declaration it resolves to.

    `holds` reads the captures by name, and `since` is the first Python version whose syntax and behavior the second form needs.
    """

    before: str
    after: str
    message: str
    holds: Callable[[File, Expression, Mapping[str, Expression]], bool] = lambda _file, _found, _held: True
    since: tuple[int, int] = (3, 0)

    def found(self, file: File, /) -> Iterable[tuple[Expression, str]]:
        """Expressions the first form matches, each with the second form over its captures."""
        return (
            (found, rendered(self.after, {name: file.text(part) for name, part in held.items()}))
            for found, held in (file.matches(self.before) if file.version >= self.since else ())
            if self.holds(file, found, held)
        )


# --- [ERRORS] ---------------------------------------------------------------------------


@lru_cache(maxsize=1)
def _opened(tree: MypyFile, version: tuple[int, int], roots: tuple[str, ...], options: tuple[str, ...], /) -> File:
    return File(tree, version, roots, options)


@dataclass
class Rule(Error):
    """Defect one module declares: the docstring documents it, `code` and `categories` select it, and `found` or its `forms` state where it holds and what replaces it.

    Refurb loads one error class and one `check` from each module, and both derive from the class.
    """

    prefix: ClassVar[str] = "TRZ"
    forms: ClassVar[tuple[Form, ...]] = ()
    edits: tuple[Edit, ...] = ()

    @override
    def __init_subclass__(cls) -> None:
        super().__init_subclass__()
        cls.name = cls.__module__.rpartition(".")[2].replace("_", "-")
        vars(sys.modules[cls.__module__])["check"] = cls.check

    @classmethod
    def at(cls, node: Context, message: str, edits: Iterable[Edit] = (), /) -> Self:
        """Finding over a node, with the edits that remove it."""
        return cls(node.line, node.column, message, line_end=node.end_line, column_end=node.end_column, edits=tuple(edits))

    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Findings of a file."""
        return (cls.at(node, form.message.format(after), (Edit.of(node, after),)) for form in cls.forms for node, after in form.found(file))

    @classmethod
    def check(cls, node: MypyFile, errors: list[Error], settings: Settings) -> None:
        """Reports the findings of a file to Refurb."""
        errors.extend(cls.found(_opened(node, settings.get_python_version(), tuple(settings.files), tuple(settings.mypy_args))))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("COPIES", "File", "Form", "Rule")
