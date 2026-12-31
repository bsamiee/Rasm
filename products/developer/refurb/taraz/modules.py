"""Typed and source analyses shared by every rule inspecting a Python module."""

from collections import Counter
from collections.abc import Collection, Iterable, Iterator, Mapping
from functools import cached_property
from itertools import chain
import os
from pathlib import Path

from expression import fst, snd
from more_itertools import map_reduce
import msgspec
from mypy.checker import flatten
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
    FuncDef,
    GDEF,
    GeneratorExpr,
    IfStmt,
    Import,
    ImportFrom,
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
    Var,
    WhileStmt,
    WithStmt,
)
from mypy.operators import op_methods, op_methods_to_symbols, reverse_op_methods
from mypy.patterns import AsPattern, MappingPattern, StarredPattern
from mypy.types import CallableType, get_proper_type, Instance, ProperType, TupleType, Type, TypeAliasType, UnionType
import refurb.types

from refurb_taraz.edits import Edit, Source
from refurb_taraz.patterns import matched, pattern, symbol
from refurb_taraz.project import Project, project
from refurb_taraz.symbols import resolved
from refurb_taraz.traversal import descended, in_frame, paired, walked

# --- [TYPES] ----------------------------------------------------------------------------


class Module(msgspec.Struct, frozen=True, eq=False, dict=True):
    """One checked module, with the analysis rules share computed at its first read."""

    tree: MypyFile
    version: tuple[int, int]
    roots: tuple[str, ...]
    options: tuple[str, ...]

    # --- [PROPERTIES]

    @cached_property
    def source(self) -> Source:
        """Text the module was checked from."""
        return Source(Path(self.tree.path).read_text(encoding="utf-8", newline=""))

    @cached_property
    def project(self) -> Project:
        """Reads across the folder of the run holding the file, or across the files named beside it, so no other folder of the run changes a finding."""
        path, *roots = (Path(os.path.abspath(at)) for at in (self.tree.path, *self.roots))
        folder = max((root for root in roots if root in path.parents), key=lambda root: len(root.parts), default=None)
        return project(refurb.types.BUILTINS_MYPY_FILE, tuple(filter(Path.is_file, roots)) if folder is None else (folder,), self.options)

    @cached_property
    def _kinds(self) -> Mapping[type, tuple[Node, ...]]:
        """Nodes by kind, less classes of unreachable code, which mypy leaves without members or bases."""
        resolvable = (node for node in walked(self.tree, Node) if not (isinstance(node, ClassDef) and node.info is CLASSDEF_NO_INFO))
        return map_reduce(resolvable, type, reducefunc=tuple)

    @cached_property
    def _calls(self) -> Mapping[str, tuple[CallExpr, ...]]:
        calls = ((owner, call) for call in self.nodes(CallExpr) if (owner := resolved(call.callee)))
        return map_reduce(calls, fst, snd, tuple)

    @cached_property
    def deferred(self) -> bool:
        """Whether the module evaluates annotations at their first read alone, as Python 3.14 and the `annotations` future do."""
        return self.version >= (3, 14) or self.tree.is_future_flag_set("annotations")

    @cached_property
    def outer(self) -> frozenset[Node]:
        """Nodes importing the module evaluates, outside every function body."""
        return frozenset(walked(self.tree, Node, children=in_frame))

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
            for part in flatten(target)
            if isinstance(part, RefExpr)
        )

    @cached_property
    def assigned_once(self) -> Mapping[SymbolNode, Expression]:
        """Values sourced from a declaration with one binding in the module."""
        return {target.node: value for _, target, value in self.bindings if isinstance(target, NameExpr) and target.node is not None and value is not None and self.written[target.node] == 1}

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
        """Exported items naming an imported module or a declaration whose fullname lies outside the module, less what the module imports in a `with` block, under settings each consumer would have to repeat."""
        guarded = frozenset(
            alias or name.partition(".")[0]
            for block in self.nodes(WithStmt)
            for found in walked(block.body, Import, ImportFrom)
            for name, alias in (found.ids if isinstance(found, Import) else found.names)
        )
        return frozenset(
            item
            for item in self.exports
            if item.value not in guarded
            and (symbol := self.tree.names.get(item.value)) is not None
            and symbol.node is not None
            and (isinstance(symbol.node, MypyFile) or symbol.node.fullname != f"{self.tree.fullname}.{item.value}")
        )

    @cached_property
    def generators(self) -> tuple[GeneratorExpr, ...]:
        """Generators no list or set comprehension holds."""
        held = frozenset(found.generator for found in self.nodes(ListComprehension, SetComprehension))
        return tuple(found for found in self.nodes(GeneratorExpr) if found not in held)

    @cached_property
    def references(self) -> Mapping[SymbolNode | None, tuple[NameExpr, ...]]:
        """Name expressions indexed by the declaration they resolve to."""
        return map_reduce(self.nodes(NameExpr), lambda name: name.node, reducefunc=tuple)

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
        return tuple(
            (found, held["count"], populated)
            for limit, positive, negative in ((0, ">", "<="), (0, "!=", "=="), (1, ">=", "<"))
            for op, populated in ((positive, True), (negative, False))
            for reverse in (op_methods_to_symbols[reverse_op_methods[op_methods[op]]],)
            for found, held in self.matches(f"count {op} {limit}", f"{limit} {reverse} count")
        )

    @cached_property
    def raised(self) -> frozenset[Node]:
        """Everything a `with pytest.raises(...)` block holds, which runs to raise."""
        raising = frozenset(call for _, call in self.calls(("_pytest.raises.raises",)))
        return frozenset(held for block in self.nodes(WithStmt) if not raising.isdisjoint(block.expr) for statement in block.body.body for held in walked(statement, Node))

    # --- [METHODS]

    def nodes[N: Node](self, *kinds: type[N]) -> tuple[N, ...]:
        """Nodes of exactly the given kinds."""
        return tuple(found for kind in kinds for found in self._kinds.get(kind, ()) if isinstance(found, kind))

    def unions(self, *kinds: type[FuncDef | AssignmentStmt]) -> Iterator[tuple[ProperType, ...]]:
        """Members of each declared union, including those in signatures and type arguments, without descending into recursive aliases."""

        def parts(declaration: Type) -> Iterable[Type]:
            match declaration:
                case TypeAliasType(is_recursive=False):
                    return (get_proper_type(declaration),)
                case Instance(args=items) | TupleType(items=items) | UnionType(items=items):
                    return items
                case CallableType(arg_types=arguments, ret_type=answer):
                    return (*arguments, answer)
                case _:
                    return ()

        declared = (node.type for node in self.nodes(*kinds) if node.type is not None)
        return (tuple(map(get_proper_type, part.items)) for part in descended(declared, parts) if isinstance(part, UnionType))

    def calls(self, owners: Collection[str], /) -> tuple[tuple[str, CallExpr], ...]:
        """Calls reaching one of the given declarations, including calls through imported names."""
        return tuple((owner, call) for owner in dict.fromkeys(owners) for call in self._calls.get(owner, ()))

    def matches(self, *forms: str) -> Iterator[tuple[Expression, Mapping[str, Expression]]]:
        """Expressions each form matches with their captures, read from the index of the form's root."""

        def candidates(root: Expression) -> Iterable[Expression]:
            match root:
                case CallExpr(callee=callee) if name := symbol(callee):
                    return (call for _, call in self.calls((name,)))
                case CallExpr(callee=MemberExpr(name=name)):
                    return (call for call in self.nodes(CallExpr) if isinstance(call.callee, MemberExpr) and call.callee.name == name)
                case GeneratorExpr():
                    return self.generators
                case _:
                    return self.nodes(type(root))

        return ((found, held) for source in forms for form in (pattern(source, self.version),) for found in candidates(form) if (held := matched(form, found)) is not None)

    def text(self, node: Context, /) -> str:
        """Whole source a node covers."""
        return self.source.text[slice(*self.source.covered(Edit.of(node)))]

    def called(self, call: CallExpr, callee: str, /) -> str:
        """Call text with just the callee replaced, keeping parentheses and comments."""
        start, end = self.source.covered(Edit.of(call))
        first, last = self.source.covered(Edit.of(call.callee))
        return self.source.text[start:first] + callee + self.source.text[last:end]

    def line(self, node: Context, /) -> str:
        """Source a node covers on its first line."""
        return self.text(node).partition("\n")[0].rstrip()

    def spelling(self, name: str, /) -> str | None:
        """A module binding a repair can use without introducing a shadowed reference."""
        return next(
            (
                spelled
                for spelled, symbol in self.tree.names.items()
                if symbol.fullname == name
                and not any(argument.name == spelled for argument in self.nodes(Var))
                and all(read.node is symbol.node for read in self.nodes(NameExpr) if read.name == spelled)
            ),
            None,
        )

    def inlined(self, declaration: Context, node: SymbolNode, replacement: Expression | FuncDef, /) -> tuple[Edit, ...]:
        """Inlines a private binding only when every read is known and the replacement keeps its name bindings."""
        scope, _, name = node.fullname.rpartition(".")
        reads = tuple(found for found in self.references.get(node, ()) if not found.is_new_def and self.text(found) == name)
        text, spelled = (
            (replacement.name, frozenset((replacement.name,))) if isinstance(replacement, FuncDef) else (self.text(replacement), frozenset(part.name for part in walked(replacement, NameExpr)))
        )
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("Module",)
