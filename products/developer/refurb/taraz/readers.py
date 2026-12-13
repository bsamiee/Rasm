"""Package-internal module names and private class members whose readers, counted across every file of the member refurb builds, number one, and private-module exports no other file reads."""

import ast
from collections import Counter
from functools import lru_cache
from io import StringIO
from itertools import chain, groupby, starmap
from pathlib import Path
import tomllib
from types import MappingProxyType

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
    Decorator,
    EllipsisExpr,
    Expression,
    FloatExpr,
    FuncDef,
    IfStmt,
    ImportFrom,
    IntExpr,
    ListExpr,
    MemberExpr,
    MypyFile,
    NameExpr,
    Node,
    OpExpr,
    OverloadedFuncDef,
    Statement,
    StrExpr,
    TempNode,
    TupleExpr,
    TypeInfo,
    UnaryExpr,
    Var,
)
from mypy.typeops import try_getting_instance_fallback
from mypy.types import get_proper_type, Instance, Type, TypeType
from mypy.util import correct_relative_import, split_target
from refurb.checks.common import get_mypy_type
from refurb.error import Error
from refurb.settings import Settings
import refurb.types

from .findings import Finding
from .traversal import Collected

# --- [MODELS] ---------------------------------------------------------------------------


class _Read(msgspec.Struct, frozen=True, kw_only=True, gc=False):
    """The typed reader and its use as a value or comparison operand."""

    reader: str | int | None
    value: bool = False
    compared: bool = False


class _Index(msgspec.Struct, frozen=True, kw_only=True):
    """Source evidence supporting typed reads, including annotations the typed visitor skips."""

    modules: frozenset[str]
    loads: MappingProxyType[tuple[str, str], int]
    annotations: MappingProxyType[tuple[str, str], tuple[int, ...]]
    imported: frozenset[tuple[str, str]]
    public: frozenset[tuple[str, str]]
    members: MappingProxyType[str, frozenset[str]]


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorNameReaders(Finding):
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


# --- [OPERATIONS] -----------------------------------------------------------------------


def _dotted(node: ast.AST, /) -> str | None:
    match node:
        case ast.Name(id=name, ctx=ast.Load()):
            return name
        case ast.Attribute(value=value, attr=attribute, ctx=ast.Load()) if (head := _dotted(value)) is not None:
            return f"{head}.{attribute}"
        case _:
            return None


@lru_cache(maxsize=1)
def _index(_builtins: MypyFile | None, roots: tuple[Path, ...], mypy_args: tuple[str, ...], /) -> _Index:
    """Read the source facts Refurb's per-file visitor cannot supply, scoped to its current mypy build."""

    def origin(module: str, statement: ast.ImportFrom) -> str:
        return correct_relative_import(module, statement.level, statement.module or "", is_init_file(paths[module]))[0]

    def loads(node: ast.AST) -> tuple[ast.Name, ...]:
        """Loads in class field annotations that can access the enclosing class namespace, lambda defaults and the first iterable of a comprehension evaluating in that namespace too."""
        match node:
            case ast.ClassDef() | ast.FunctionDef() | ast.AsyncFunctionDef():
                return ()
            case ast.Name(ctx=ast.Load()):
                return (node,)
            case (
                ast.AnnAssign(annotation=part, simple=1)
                | ast.Lambda(args=part)
                | ast.ListComp(generators=[ast.comprehension(iter=part), *_])
                | ast.SetComp(generators=[ast.comprehension(iter=part), *_])
                | ast.DictComp(generators=[ast.comprehension(iter=part), *_])
                | ast.GeneratorExp(generators=[ast.comprehension(iter=part), *_])
            ):
                return loads(part)
            case ast.stmt() | ast.ExceptHandler() | ast.match_case():
                return tuple(chain.from_iterable(loads(child) for child in ast.iter_child_nodes(node) if isinstance(child, ast.stmt | ast.ExceptHandler | ast.match_case)))
            case _:
                return tuple(chain.from_iterable(map(loads, ast.iter_child_nodes(node))))

    sources, _ = process_options(
        [*map(str, roots), *mypy_args, "--exclude", r".*\.pyi", "--explicit-package-bases", "--namespace-packages", "--allow-redefinition"], stdout=StringIO(), stderr=StringIO()
    )
    paths = {source.module: source.path for source in sources if source.path is not None}
    trees = {module: ast.parse(Path(path).read_bytes()) for module, path in paths.items()}
    nodes = {module: tuple(ast.walk(tree)) for module, tree in trees.items()}

    def export_list(statement: ast.stmt) -> tuple[ast.expr, ...]:
        match statement:
            case ast.Assign(targets=targets, value=ast.List(elts=items) | ast.Tuple(elts=items)) if any(isinstance(target, ast.Name) and target.id == "__all__" for target in targets):
                return tuple(items)
            case ast.AnnAssign(target=ast.Name(id="__all__"), value=ast.List(elts=items) | ast.Tuple(elts=items)):
                return tuple(items)
            case _:
                return ()

    exports = {
        module: tuple(item.value for statement in tree.body for item in export_list(statement) if isinstance(item, ast.Constant) and isinstance(item.value, str)) for module, tree in trees.items()
    }
    imports = tuple(
        (module, source, alias.name)
        for module, found in nodes.items()
        for statement in found
        if isinstance(statement, ast.ImportFrom) and (source := origin(module, statement)) in trees
        for alias in statement.names
    )
    aliases = sorted(
        ((module, alias), target)
        for module, found in nodes.items()
        for statement in found
        for alias, target in (
            tuple((alias.asname, alias.name) if alias.asname is not None else (root, root) for alias in statement.names for root in (alias.name.partition(".")[0],))
            if isinstance(statement, ast.Import)
            else tuple((alias.asname or alias.name, f"{origin(module, statement)}.{alias.name}") for alias in statement.names)
            if isinstance(statement, ast.ImportFrom)
            else ()
        )
    )
    bindings = {key: tuple(target for _, target in group) for key, group in groupby(aliases, key=lambda entry: entry[0])}
    qualified = frozenset(
        (source, tail.partition(".")[0])
        for module, found in nodes.items()
        for read in found
        if isinstance(read, ast.Attribute) and (dotted := _dotted(read)) is not None
        for prefix, _, suffix in (dotted.partition("."),)
        for target in bindings.get((module, prefix), ())
        if (reached := split_target(trees, f"{target}.{suffix}")) is not None
        for source, tail in (reached,)
        if source != module
    )
    annotated = sorted(
        ((f"{module}.{statement.name}", use.id), use.lineno)
        for module, tree in trees.items()
        for statement in tree.body
        if isinstance(statement, ast.ClassDef)
        for use in chain.from_iterable(map(loads, statement.body))
    )
    own_receivers = frozenset(
        read
        for found in nodes.values()
        for owner in found
        if isinstance(owner, ast.ClassDef)
        for method in owner.body
        if isinstance(method, ast.FunctionDef | ast.AsyncFunctionDef)
        if not any(isinstance(decorator, ast.Name) and decorator.id == "staticmethod" for decorator in method.decorator_list)
        if (receiver := next(iter((*method.args.posonlyargs, *method.args.args)), None)) is not None
        for statement in method.body
        for read in ast.walk(statement)
        if isinstance(read, ast.Attribute) and isinstance(read.value, ast.Name) and read.value.id == receiver.arg
    )
    manifests = frozenset(manifest for root in roots if (manifest := next(filter(Path.is_file, (path / "pyproject.toml" for path in (root, *root.parents))), None)) is not None)
    return _Index(
        modules=frozenset(trees),
        loads=MappingProxyType(Counter((module, read.id) for module, found in nodes.items() for read in found if isinstance(read, ast.Name) and isinstance(read.ctx, ast.Load))),
        annotations=MappingProxyType({key: tuple(line for _, line in group) for key, group in groupby(annotated, key=lambda entry: entry[0])}),
        imported=qualified | frozenset((source, name) for module, source, name in imports if module != source),
        public=frozenset((
            *(
                (source, name)
                for manifest in manifests
                for group in catch(Path.read_text, exception=OSError)(manifest)
                .map(lambda text: tomllib.loads(text).get("project", {}))
                .map(lambda project: msgspec.convert((project.get("scripts", {}), project.get("gui-scripts", {}), *project.get("entry-points", {}).values()), type=tuple[dict[str, str], ...]))
                .default_value(())
                for target in group.values()
                for source, _, name in (target.partition(":"),)
            ),
            *((module, name) for module, names in exports.items() if not any(part.startswith("_") for part in module.split(".")) for name in names),
            *(
                (source, name)
                for found in nodes.values()
                for literal in found
                if isinstance(literal, ast.Constant) and isinstance(literal.value, str)
                for source, colon, name in (literal.value.partition(":"),)
                if colon and source in trees
            ),
            *(
                key
                for module, source, name in imports
                if is_init_file(paths[module])
                for key in ((source, name), *((f"{source}.{name}", exported) for exported in exports.get(f"{source}.{name}", ())))
            ),
        )),
        members=MappingProxyType({
            name: frozenset(module for _, module in group)
            for name, group in groupby(
                sorted(
                    (read.attr, module)
                    for module, found in nodes.items()
                    for read in found
                    if isinstance(read, ast.Attribute) and read not in own_receivers and read.attr.startswith("_") and not read.attr.endswith("_")
                ),
                key=lambda entry: entry[0],
            )
        }),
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
    A name an entry exports, an `__all__` name of a module an entry exports or of a module with no private path part, a class field an annotation declares, and a constant each read builds again with a reader outside import time are no candidates.
    """

    def units(statement: Statement) -> tuple[tuple[str | int | None, Node, bool], ...]:
        match statement:
            case FuncDef() | OverloadedFuncDef():
                return ((statement.fullname, statement, False),)
            case Decorator(func=function, decorators=decorators):
                return tuple((statement.fullname, part, part is not function) for part in (function, *decorators))
            case ClassDef(defs=block):
                return (
                    *((statement.fullname, part, True) for part in (*statement.base_type_exprs, *statement.decorators, *statement.keywords.values())),
                    *((member.fullname if isinstance(member, FuncDef | Decorator | OverloadedFuncDef) else member.line, member, False) for member in block.body),
                )
            case IfStmt(expr=[ComparisonExpr(operands=[NameExpr(name="__name__"), StrExpr(value="__main__")])]):
                return ((None, statement, True),)
            case _:
                return ((statement.line, statement, False),)

    def keyed(reference: NameExpr | MemberExpr) -> tuple[tuple[str, str], ...]:
        typed = get_mypy_type(reference.expr) if isinstance(reference, MemberExpr) and not reference.fullname else None
        proper = get_proper_type(typed) if isinstance(typed, Type) else typed
        match reference.fullname, try_getting_instance_fallback(proper.item if isinstance(proper, TypeType) else proper) if isinstance(proper, Type) else proper:
            case name, _ if name:
                return ((name.rpartition(".")[0], reference.name),)
            case _, (TypeInfo() as info) | Instance(type=info) if (owner := info.get_containing_type_info(reference.name)) is not None:
                return ((owner.fullname, reference.name),)
            case _:
                return ()

    index = _index(refurb.types.BUILTINS_MYPY_FILE, tuple(Path(found).resolve() for found in settings.files), tuple(settings.mypy_args))
    module = node.fullname
    entry = node.is_package_init_file()
    deferred = settings.get_python_version() >= (3, 14) or node.is_future_flag_set("annotations")
    declared = tuple(
        ((scope, name), declaration, value)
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
    )
    found = tuple(
        (key, reference, _Read(reader=reader, value=held or reference not in callees, compared=reference in operands))
        for reader, unit, held in chain.from_iterable(map(units, node.defs))
        for nodes in (Collected(unit, (NameExpr, MemberExpr, CallExpr, ComparisonExpr)).nodes,)
        for callees, operands in (
            (frozenset(part.callee for part in nodes if isinstance(part, CallExpr)), frozenset(chain.from_iterable(part.operands for part in nodes if isinstance(part, ComparisonExpr)))),
        )
        for reference in nodes
        if isinstance(reference, MemberExpr) or (isinstance(reference, NameExpr) and not reference.is_new_def)
        for key in keyed(reference)
    )
    reads = {key: tuple(read for _, _, read in group) for key, group in groupby(sorted(found, key=lambda entry: entry[0]), key=lambda entry: entry[0])}
    outside: dict[tuple[str, str], Node] = {
        **{key: reference for key, reference, _ in reversed(found) if isinstance(reference, MemberExpr)},
        **{(correct_relative_import(module, imported.relative, imported.id, entry)[0], name): imported for imported in node.imports if isinstance(imported, ImportFrom) for name, _ in imported.names},
    }
    errors.extend(
        starmap(
            ErrorNameReaders.from_node,
            chain(
                (
                    (declaration, f"`{name}` has one reader, rebuild `{site.reader if isinstance(site.reader, str) else f'{module}:{site.reader}'}` to perform its steps and delete it")
                    for (scope, name), declaration, value in declared
                    if (scope, name) not in index.imported
                    if (index.loads.get((module, name), 0) <= len(reads.get((scope, name), ())) if scope == module else index.members.get(name, frozenset()) <= {module})
                    for sites in ((*reads.get((scope, name), ()), *(_Read(reader=line) for line in index.annotations.get((scope, name), ()) if deferred or declaration.line < line)),)
                    if len(sites) == 1
                    for site in sites
                    if site.reader not in {None, f"{scope}.{name}"}
                    if (not site.value if value is None else (isinstance(site.reader, int) or not _rebuilt(value)) and not (site.compared and _inexact(value)))
                ),
                (
                    (declaration, f"`{name}` has no reader, delete it")
                    for (scope, name), declaration, _ in declared
                    if name.startswith("_") and (scope, name) not in index.imported and (scope, name) not in index.annotations
                    if ((module, name) not in index.loads if scope == module else (scope, name) not in reads and name not in index.members)
                ),
                (
                    (found, f"`{name}` is read outside `{source}`, rebuild its reader around the capability the owning module exposes")
                    for (source, name), found in outside.items()
                    if source != module and source in index.modules and name.startswith("_") and not name.startswith("__") and f"{source}.{name}" not in index.modules
                ),
                (
                    (item, f"`{item.value}` has no reader outside its file, remove it from `__all__`")
                    for target, value in (() if entry or not any(part.startswith("_") for part in module.split(".")) else chain.from_iterable(map(_assigned, node.defs)))
                    if target.name == "__all__" and isinstance(value, ListExpr | TupleExpr)
                    for item in value.items
                    if isinstance(item, StrExpr) and (module, item.value) not in index.public and (module, item.value) not in index.imported
                ),
            ),
        )
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorNameReaders", "check")
