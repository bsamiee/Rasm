"""Package-internal module names and private class members whose readers, counted across every file of the member refurb builds, number one, and private-module exports no other file reads."""

import ast
from collections import Counter, defaultdict
from collections.abc import Callable, Iterator, Mapping
from functools import cache
from io import StringIO
from itertools import chain, starmap
from pathlib import Path
import tomllib
from types import MappingProxyType
from typing import override

from expression.extra.result import catch
import msgspec
from mypy.main import process_options
from mypy.modulefinder import is_init_file
from mypy.nodes import (
    AssignmentStmt,
    BytesExpr,
    CallExpr,
    ClassDef,
    ComparisonExpr,
    ComplexExpr,
    ConditionalExpr,
    Decorator,
    DictionaryComprehension,
    EllipsisExpr,
    Expression,
    ExpressionStmt,
    FloatExpr,
    ForStmt,
    FuncDef,
    FuncItem,
    GeneratorExpr,
    IfStmt,
    ImportFrom,
    IntExpr,
    ListExpr,
    MatchStmt,
    MemberExpr,
    MypyFile,
    NameExpr,
    Node,
    OpExpr,
    OverloadedFuncDef,
    ReturnStmt,
    Statement,
    StrExpr,
    TempNode,
    TupleExpr,
    TypeInfo,
    UnaryExpr,
    Var,
    WhileStmt,
)
from mypy.typeops import try_getting_instance_fallback
from mypy.types import get_proper_type, Instance, Type, TypeType
from mypy.util import correct_relative_import, split_target

from refurb.checks.common import get_mypy_type
from refurb.error import Error
from refurb.settings import Settings

from ._findings import RasmError
from ._loops import Traverser

# --- [MODELS] ---------------------------------------------------------------------------


class _Read(msgspec.Struct, frozen=True, kw_only=True, gc=False):
    """A read from mypy's typed tree or the source tree: its module, the fullname of the function or class or the line of the statement reading it (`None` under `__main__`), its nesting, and its use as a value or comparison operand.

    Each enclosing branch, loop, comprehension, match, lambda, or local function nests one level, a chained `elif` or conditional alternative none.
    """

    module: str
    reader: str | int | None
    level: int
    value: bool
    compared: bool


class _Index(msgspec.Struct, frozen=True, kw_only=True):
    """Source reads of every member file, including class field annotations that mypy's typed tree does not traverse."""

    loads: MappingProxyType[str, Counter[str]]
    readers: MappingProxyType[tuple[str, str], tuple[_Read, ...]]
    imported: frozenset[tuple[str, str]]
    public: frozenset[tuple[str, str]]
    members: MappingProxyType[str, frozenset[str]]


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorNameReadersError(RasmError):
    """Package-internal module function or constant, or private class member, read once by one function, method, or statement across the member or by none, a private name another file reads, or a private module's `__all__` name no other file reads.

    Bad:

    ```
    def _scaled(value: float) -> float:
        return value * 2.0


    def area(width: float, height: float) -> float:
        return _scaled(width) * height


    __all__ = ["area", "helper"]
    ```

    Good:

    ```
    def area(width: float, height: float) -> float:
        return width * 2.0 * height


    __all__ = ["area"]
    ```
    """

    code = 106
    categories = ("readability",)


# --- [SERVICES] -------------------------------------------------------------------------


class _Walk(Traverser):
    """Names one reading unit reads with the nesting of each read, the callees of its calls, the operands of its comparisons, and the deepest nesting under its root."""

    def __init__(self, root: Node) -> None:
        """Holds no read yet, the root and each chained `elif` or conditional alternative adding no level."""
        super().__init__()
        self.found: list[tuple[NameExpr | MemberExpr, int]] = []
        self.callees: set[Expression] = set()
        self.operands: set[Expression] = set()
        self.flat: set[Node] = {root}
        self.level = 0
        self.depth = 0

    def _nested[N: Node](self, o: N, visit: Callable[[N], None], /) -> None:
        step = o not in self.flat
        self.level += step
        self.depth = max(self.depth, self.level)
        visit(o)
        self.level -= step

    @override
    def visit_if_stmt(self, o: IfStmt) -> None:
        chained = o.else_body.body if o.else_body is not None else []
        self.flat.update(held for held in chained if len(chained) == 1 and isinstance(held, IfStmt))
        self._nested(o, super().visit_if_stmt)

    @override
    def visit_conditional_expr(self, o: ConditionalExpr) -> None:
        self.flat.update((o.else_expr,) if isinstance(o.else_expr, ConditionalExpr) else ())
        self._nested(o, super().visit_conditional_expr)

    @override
    def visit_for_stmt(self, o: ForStmt) -> None:
        self._nested(o, super().visit_for_stmt)

    @override
    def visit_while_stmt(self, o: WhileStmt) -> None:
        self._nested(o, super().visit_while_stmt)

    @override
    def visit_generator_expr(self, o: GeneratorExpr) -> None:
        self._nested(o, super().visit_generator_expr)

    @override
    def visit_dictionary_comprehension(self, o: DictionaryComprehension) -> None:
        self._nested(o, super().visit_dictionary_comprehension)

    @override
    def visit_match_stmt(self, o: MatchStmt) -> None:
        self._nested(o, super().visit_match_stmt)

    @override
    def visit_func(self, o: FuncItem) -> None:
        self._nested(o, super().visit_func)

    @override
    def visit_comparison_expr(self, o: ComparisonExpr) -> None:
        self.operands.update(o.operands)
        super().visit_comparison_expr(o)

    @override
    def visit_call_expr(self, o: CallExpr) -> None:
        self.callees.add(o.callee)
        super().visit_call_expr(o)

    @override
    def visit_name_expr(self, o: NameExpr) -> None:
        if not o.is_new_def:
            self.found.append((o, self.level))

    @override
    def visit_member_expr(self, o: MemberExpr) -> None:
        self.found.append((o, self.level))
        super().visit_member_expr(o)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _dotted(node: ast.AST, bound: Mapping[str, str], /) -> str | None:
    match node:
        case ast.Name(id=name, ctx=ast.Load()):
            return bound.get(name)
        case ast.Attribute(value=value, attr=attribute, ctx=ast.Load()) if (head := _dotted(value, bound)) is not None:
            return f"{head}.{attribute}"
        case _:
            return None


def _class_annotation_loads(definition: ast.ClassDef, /) -> Iterator[ast.Name]:
    """Yields loads in field annotations that can access the enclosing class namespace. Lambda defaults and the first iterable of a comprehension evaluate in that namespace too."""
    pending: list[ast.AST | None] = [None, *definition.body]
    for node in iter(pending.pop, None):
        match node:
            case ast.ClassDef() | ast.FunctionDef() | ast.AsyncFunctionDef():
                pass
            case ast.Name(ctx=ast.Load()):
                yield node
            case (
                ast.AnnAssign(annotation=part, simple=1)
                | ast.Lambda(args=part)
                | ast.ListComp(generators=[ast.comprehension(iter=part), *_])
                | ast.SetComp(generators=[ast.comprehension(iter=part), *_])
                | ast.DictComp(generators=[ast.comprehension(iter=part), *_])
                | ast.GeneratorExp(generators=[ast.comprehension(iter=part), *_])
            ):
                pending.append(part)
            case ast.stmt() | ast.ExceptHandler() | ast.match_case():
                pending.extend(child for child in ast.iter_child_nodes(node) if isinstance(child, ast.stmt | ast.ExceptHandler | ast.match_case))
            case _:
                pending.extend(ast.iter_child_nodes(node))


@cache
def _index(roots: tuple[Path, ...], mypy_args: tuple[str, ...], /) -> _Index:
    """Walks every member file once: resolved imports, reads with their nesting, private attribute reads, manifest entry points, `<module>:<name>` strings, and the `__all__` of each module an entry exports or a consumer imports by a public path."""
    sources, _ = process_options(
        [*map(str, roots), *mypy_args, "--exclude", r".*\.pyi", "--explicit-package-bases", "--namespace-packages", "--allow-redefinition"], stdout=StringIO(), stderr=StringIO()
    )
    paths = {source.module: source.path for source in sources if source.path is not None}
    trees = {module: ast.parse(Path(path).read_bytes()) for module, path in paths.items()}
    readers: defaultdict[tuple[str, str], list[_Read]] = defaultdict(list)
    imported: set[tuple[str, str]] = set()
    members: defaultdict[str, set[str]] = defaultdict(set)
    loads: dict[str, Counter[str]] = {module: Counter() for module in trees}
    bound: dict[str, dict[str, str]] = {module: {} for module in trees}
    annotated: dict[ast.AST, tuple[str, str]] = {}
    pending: list[tuple[str, str | int | None, bool, ast.AST, ast.AST | None, int] | None] = [None]
    exports: dict[str, tuple[str, ...]] = {}
    public: set[tuple[str, str]] = {
        (source, name)
        for root in roots
        for group in catch(Path.read_text, exception=OSError)(root / "pyproject.toml")
        .map(lambda text: tomllib.loads(text).get("project", {}))
        .map(lambda project: msgspec.convert((project.get("scripts", {}), project.get("gui-scripts", {}), *project.get("entry-points", {}).values()), type=tuple[dict[str, str], ...]))
        .default_value(())
        for target in group.values()
        for source, _, name in (target.partition(":"),)
    }
    for module, statement in ((module, statement) for module, tree in trees.items() for statement in tree.body):
        match statement:
            case ast.FunctionDef(name=name) | ast.AsyncFunctionDef(name=name):
                pending.extend((module, f"{module}.{name}", part is not statement, part, None, 0) for part in (statement, *statement.decorator_list))
            case ast.ClassDef(name=name, body=body):
                scope = f"{module}.{name}"
                annotated.update((load, (scope, load.id)) for load in _class_annotation_loads(statement))
                pending.extend((
                    *((module, scope, True, part, None, 0) for part in (*statement.bases, *statement.keywords, *statement.decorator_list, *statement.type_params)),
                    *((module, f"{scope}.{member.name}" if isinstance(member, ast.FunctionDef | ast.AsyncFunctionDef) else member.lineno, False, member, None, 0) for member in body),
                ))
            case ast.If(test=ast.Compare(left=ast.Name(id="__name__"), comparators=[ast.Constant(value="__main__")])):
                pending.append((module, None, True, statement, None, 0))
            case ast.Assign(targets=[ast.Name(id="__all__")], value=ast.List(elts=items) | ast.Tuple(elts=items)):
                exports[module] = tuple(item.value for item in items if isinstance(item, ast.Constant) and isinstance(item.value, str))
            case ast.Import(names=names):
                bound[module].update((alias.asname, alias.name) if alias.asname is not None else (root, root) for alias in names for root in (alias.name.partition(".")[0],))
            case ast.ImportFrom(names=names):
                source, _ = correct_relative_import(module, statement.level, statement.module or "", is_init_file(paths[module]))
                bound[module].update((alias.asname or alias.name, f"{source}.{alias.name}") for alias in names)
                pending.append((module, statement.lineno, False, statement, None, 0))
            case _:
                pending.append((module, statement.lineno, False, statement, None, 0))
    public.update((module, name) for module, names in exports.items() if not any(part.startswith("_") for part in module.split(".")) for name in names)
    for module, reader, held, node, parent, outer in iter(pending.pop, None):
        level = outer + (
            parent is not None
            and isinstance(
                node,
                ast.If
                | ast.IfExp
                | ast.For
                | ast.AsyncFor
                | ast.While
                | ast.Match
                | ast.ListComp
                | ast.SetComp
                | ast.DictComp
                | ast.GeneratorExp
                | ast.Lambda
                | ast.FunctionDef
                | ast.AsyncFunctionDef,
            )
            and not (isinstance(parent, ast.If | ast.IfExp) and type(node) is type(parent) and parent.orelse in (node, [node]))
        )
        pending.extend((module, reader, held, child, node, level) for child in ast.iter_child_nodes(node))
        match node:
            case ast.Name(id=name, ctx=ast.Load()):
                loads[module][name] += 1
            case ast.Attribute(attr=name) if name.startswith("_") and not name.endswith("_"):
                members[name].add(module)
            case ast.Constant(value=str(text)):
                public.update((source, name) for source, colon, name in (text.partition(":"),) if colon and source in trees)
            case ast.ImportFrom(names=names) if (source := correct_relative_import(module, node.level, node.module or "", is_init_file(paths[module]))[0]) in trees:
                keys = tuple((source, alias.name) for alias in names)
                imported.update(() if source == module else keys)
                public.update((*keys, *((space, name) for space in map(".".join, keys) for name in exports.get(space, ()))) if is_init_file(paths[module]) else ())
            case _:
                pass
        reached = None if isinstance(parent, ast.Attribute) or (dotted := _dotted(node, bound[module])) is None else split_target(trees, dotted)
        for key in filter(None, (annotated.get(node), None if reached is None else (reached[0], reached[1].partition(".")[0]))):
            value = held or not (isinstance(parent, ast.Call) and parent.func is node)
            readers[key].append(_Read(module=module, reader=reader, level=level, value=value, compared=isinstance(parent, ast.Compare)))
            imported.update((key,) if reader is None or key[0] != module else ())
    return _Index(
        loads=MappingProxyType(loads),
        readers=MappingProxyType({key: tuple(found) for key, found in readers.items()}),
        imported=frozenset(imported),
        public=frozenset(public),
        members=MappingProxyType({name: frozenset(found) for name, found in members.items()}),
    )


def _rebuilt(expression: Expression, /) -> bool:
    """Whether each read of a value builds it again: `False` for a value the compiler folds or a member another name states, `True` for a call, display, lambda, and an operation or tuple over a member."""
    match expression:
        case IntExpr() | FloatExpr() | ComplexExpr() | StrExpr() | BytesExpr() | EllipsisExpr() | NameExpr(fullname="builtins.True" | "builtins.False" | "builtins.None") | MemberExpr(expr=NameExpr()):
            return False
        case UnaryExpr(expr=MemberExpr()) | OpExpr(left=MemberExpr()) | OpExpr(right=MemberExpr()):
            return True
        case UnaryExpr(expr=part) | MemberExpr(expr=MemberExpr() as part):
            return _rebuilt(part)
        case OpExpr(left=left, right=right):
            return _rebuilt(left) or _rebuilt(right)
        case TupleExpr(items=items):
            return any(_rebuilt(item) or isinstance(item, MemberExpr) for item in items)
        case _:
            return True


def _inexact(expression: Expression, /) -> bool:
    match expression:
        case FloatExpr() | ComplexExpr():
            return True
        case UnaryExpr(expr=operand):
            return _inexact(operand)
        case _:
            return False


def _assigned(statement: Statement, /) -> tuple[tuple[NameExpr, Expression], ...]:
    match statement:
        case AssignmentStmt(lvalues=[NameExpr(node=Var(is_initialized_in_class=True, is_classvar=False))], unanalyzed_type=Type(), is_final_def=False) | AssignmentStmt(rvalue=TempNode()):
            return ()
        case AssignmentStmt(lvalues=[NameExpr(node=Var()) as target], rvalue=value):
            return ((target, value),)
        case _:
            return ()


# --- [COMPOSITION] ----------------------------------------------------------------------


def check(node: MypyFile, errors: list[Error], settings: Settings) -> None:
    """Reports a candidate read once, a private candidate nothing reads, another module's private name the file imports or reads through that module, and a private module's `__all__` name no other file reads.

    Candidates are module functions, constants, and private class members no base declares, each read under the scope mypy resolves for it: its module, or the class whose body declares a member read through an instance, a class, or `self`.
    A one-reader candidate is reported while the nesting of its read and the depth of its body sum to 3 or less, a body of more than one returned expression one level deeper as the local function it folds into, and every candidate takes a single read.
    A name an entry exports, an `__all__` name of a module an entry exports or of a module with no private path part, a class field an annotation declares, and a constant each read builds again with a reader outside import time are no candidates.
    """
    index = _index(tuple(Path(found).resolve() for found in settings.files), tuple(settings.mypy_args))
    module = node.fullname
    entry = node.is_package_init_file()
    deferred = settings.get_python_version() >= (3, 14) or node.is_future_flag_set("annotations")
    units: list[tuple[str | int | None, Node, bool]] = []
    for statement in node.defs:
        match statement:
            case FuncDef() | OverloadedFuncDef():
                units.append((statement.fullname, statement, False))
            case Decorator(func=function, decorators=decorators):
                units.extend((statement.fullname, part, part is not function) for part in (function, *decorators))
            case ClassDef(defs=block):
                units.extend((
                    *((statement.fullname, part, True) for part in (*statement.base_type_exprs, *statement.decorators, *statement.keywords.values())),
                    *((member.fullname if isinstance(member, FuncDef | Decorator | OverloadedFuncDef) else member.line, member, False) for member in block.body),
                ))
            case IfStmt(expr=[ComparisonExpr(operands=[NameExpr(name="__name__"), StrExpr(value="__main__")])]):
                units.append((None, statement, True))
            case _:
                units.append((statement.line, statement, False))
    declared = tuple(
        ((scope, name), declaration, value, sources)
        for scope, info, body in (() if entry else ((module, None, node.defs), *((found.info.fullname, found.info, found.defs.body) for found in node.defs if isinstance(found, ClassDef))))
        for assigned in (tuple(chain.from_iterable(map(_assigned, body))),)
        for once in (Counter(target.name for target, _ in assigned),)
        for declaration, value in (
            *((target, value) for target, value in assigned if once[target.name] == 1),
            *((member, None) for member in body if isinstance(member, FuncDef) or (info is not None and isinstance(member, Decorator) and not member.decorators)),
        )
        for name in (declaration.name,)
        if (scope, name) not in index.public
        if (
            not name.startswith("__")
            if info is None
            else not info.is_enum and name.startswith("_") and not name.endswith("_") and not info.names[name].plugin_generated and not any(name in base.names for base in info.mro[1:])
        )
        for sources in (tuple(read for read in index.readers.get((scope, name), ()) if scope == module or deferred or (isinstance(read.reader, int) and declaration.line < read.reader)),)
    )
    reads: defaultdict[tuple[str, str], list[_Read]] = defaultdict(list)
    depths: defaultdict[str | int | None, int] = defaultdict(int)
    outside: dict[tuple[str, str], Node] = {
        (correct_relative_import(module, found.relative, found.id, entry)[0], name): found for found in node.imports if isinstance(found, ImportFrom) for name, _ in found.names
    }
    for reader, unit, held in units:
        body = unit.func if isinstance(unit, Decorator) else unit
        walk = _Walk(body)
        walk.accept(unit)
        steps = [type(step) for step in body.body.body if not (isinstance(step, ExpressionStmt) and isinstance(step.expr, StrExpr))] if isinstance(body, FuncDef) else []
        depths[reader] = max(depths[reader], walk.depth + (steps not in ([], [ReturnStmt])))
        for reference, level in walk.found:
            typed = get_mypy_type(reference.expr) if isinstance(reference, MemberExpr) and not reference.fullname else None
            proper = get_proper_type(typed) if isinstance(typed, Type) else typed
            receiver = try_getting_instance_fallback(proper.item if isinstance(proper, TypeType) else proper) if isinstance(proper, Type) else proper
            match reference.fullname, receiver:
                case name, _ if name:
                    key = (name.rpartition(".")[0], reference.name)
                case _, (TypeInfo() as info) | Instance(type=info) if (owner := info.get_containing_type_info(reference.name)) is not None:
                    key = (owner.fullname, reference.name)
                case _:
                    continue
            reads[key].append(_Read(module=module, reader=reader, level=level, value=held or reference not in walk.callees, compared=reference in walk.operands))
            outside.update(() if isinstance(reference, NameExpr) or key in outside else ((key, reference),))
    errors.extend(
        starmap(
            ErrorNameReadersError.from_node,
            chain(
                (
                    (declaration, f"`{name}` has one reader, move it into `{site.reader if isinstance(site.reader, str) else f'{site.module}:{site.reader}'}`")
                    for (scope, name), declaration, value, sources in declared
                    if (index.loads[module][name] <= len(reads[scope, name]) if scope == module else index.members.get(name, frozenset()) <= {module})
                    for sites in ((*reads[scope, name], *(read for read in sources if read.module != module or scope != module)),)
                    if len(sites) == 1
                    for site in sites
                    if site.reader not in {None, f"{scope}.{name}"}
                    if (not site.value if value is None else (isinstance(site.reader, int) or not _rebuilt(value)) and not (site.compared and _inexact(value)))
                    if site.level + depths[f"{scope}.{name}" if value is None else declaration.line] <= 3
                ),
                (
                    (declaration, f"`{name}` has no reader, delete it")
                    for (scope, name), declaration, _, sources in declared
                    if name.startswith("_") and not sources and (name not in index.loads[module] if scope == module else not reads[scope, name] and name not in index.members)
                ),
                (
                    (found, f"`{name}` is read outside `{source}`, name it without `_` there and list it in its `__all__`")
                    for (source, name), found in outside.items()
                    if source != module and source in index.loads and name.startswith("_") and not name.startswith("__") and f"{source}.{name}" not in index.loads
                ),
                (
                    (item, f"`{item.value}` has no reader outside its file, remove it from `__all__` and prefix it with `_`")
                    for target, value in (() if entry or not any(part.startswith("_") for part in module.split(".")) else chain.from_iterable(map(_assigned, node.defs)))
                    if target.name == "__all__" and isinstance(value, ListExpr | TupleExpr)
                    for item in value.items
                    if isinstance(item, StrExpr) and (module, item.value) not in index.public and (module, item.value) not in index.imported
                ),
            ),
        )
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorNameReadersError", "check")
