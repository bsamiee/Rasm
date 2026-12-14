"""Reads of module names and private members across every file of one Refurb run, from source text a typed tree leaves out."""

import ast
from collections import Counter
from collections.abc import Iterator, Mapping
from functools import lru_cache
from io import StringIO
from itertools import chain, groupby
from pathlib import Path
import tomllib
from types import MappingProxyType

from expression.extra.result import catch
import msgspec
from mypy.main import process_options
from mypy.modulefinder import is_init_file
from mypy.nodes import MypyFile
from mypy.util import correct_relative_import, split_target

# --- [MODELS] ---------------------------------------------------------------------------


class Project(msgspec.Struct, frozen=True, kw_only=True):
    """Names files load, import, and publish, each keyed by its module or class and its own name, and the names strings spell, whose readers no tree resolves."""

    modules: frozenset[str]
    loads: Mapping[tuple[str, str], int]
    annotations: Mapping[tuple[str, str], tuple[int, ...]]
    imported: frozenset[tuple[str, str]]
    public: frozenset[tuple[str, str]]
    members: Mapping[str, frozenset[str]]
    spelled: frozenset[str]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _grouped[K, V](pairs: Iterator[tuple[K, V]], /) -> dict[K, tuple[V, ...]]:
    return {key: tuple(value for _, value in group) for key, group in groupby(sorted(pairs), key=lambda pair: pair[0])}


def _dotted(node: ast.AST, /) -> str:
    match node:
        case ast.Name(id=name, ctx=ast.Load()):
            return name
        case ast.Attribute(value=value, attr=attribute, ctx=ast.Load()) if head := _dotted(value):
            return f"{head}.{attribute}"
        case _:
            return ""


def _loads(node: ast.AST, /) -> Iterator[ast.Name]:
    """Loads in field annotations that read the enclosing class namespace, lambda defaults and the first iterable of a comprehension evaluating there too."""
    match node:
        case ast.ClassDef() | ast.FunctionDef() | ast.AsyncFunctionDef():
            return iter(())
        case ast.Name(ctx=ast.Load()):
            return iter((node,))
        case ast.AnnAssign(annotation=part, simple=1) | ast.Lambda(args=part):
            return _loads(part)
        case ast.ListComp(generators=[first, *_]) | ast.SetComp(generators=[first, *_]) | ast.DictComp(generators=[first, *_]) | ast.GeneratorExp(generators=[first, *_]):
            return _loads(first.iter)
        case ast.stmt() | ast.ExceptHandler() | ast.match_case():
            return chain.from_iterable(_loads(child) for child in ast.iter_child_nodes(node) if isinstance(child, ast.stmt | ast.ExceptHandler | ast.match_case))
        case _:
            return chain.from_iterable(map(_loads, ast.iter_child_nodes(node)))


def _entries(root: Path, /) -> Iterator[tuple[str, str]]:
    """Modules and names the nearest manifest above a root starts as commands and entry points."""
    return (
        (module, name)
        for manifest in (next(filter(Path.is_file, (folder / "pyproject.toml" for folder in (root, *root.parents))), None),)
        if manifest is not None
        for group in catch(Path.read_text, exception=OSError)(manifest)
        .map(lambda text: tomllib.loads(text).get("project", {}))
        .map(lambda project: msgspec.convert((project.get("scripts", {}), project.get("gui-scripts", {}), *project.get("entry-points", {}).values()), type=tuple[dict[str, str], ...]))
        .default_value(())
        for target in group.values()
        for module, _, name in (target.partition(":"),)
    )


# --- [COMPOSITION] ----------------------------------------------------------------------


@lru_cache(maxsize=1)
def project(_build: MypyFile | None, roots: tuple[Path, ...], options: tuple[str, ...], /) -> Project:
    """Reads the files one mypy build checks, once per build."""

    def members(nodes: tuple[ast.AST, ...]) -> Iterator[str]:
        """Private members read past a method's own receiver."""
        own = frozenset(
            read
            for owner in nodes
            if isinstance(owner, ast.ClassDef)
            for method in owner.body
            if isinstance(method, ast.FunctionDef | ast.AsyncFunctionDef)
            if not any(isinstance(decorator, ast.Name) and decorator.id == "staticmethod" for decorator in method.decorator_list)
            for receiver in (*method.args.posonlyargs, *method.args.args)[:1]
            for statement in method.body
            for read in ast.walk(statement)
            if isinstance(read, ast.Attribute) and isinstance(read.value, ast.Name) and read.value.id == receiver.arg
        )
        return (read.attr for read in nodes if isinstance(read, ast.Attribute) and read not in own and read.attr.startswith("_") and not read.attr.endswith("_"))

    sources, _ = process_options(
        [*map(str, roots), *options, "--exclude", r".*\.pyi", "--explicit-package-bases", "--namespace-packages", "--allow-redefinition"], stdout=StringIO(), stderr=StringIO()
    )
    paths = {source.module: source.path for source in sources if source.path is not None}
    trees = {module: ast.parse(Path(path).read_bytes()) for module, path in paths.items()}
    nodes = {module: tuple(ast.walk(tree)) for module, tree in trees.items()}
    exports = {
        module: tuple(
            item.value
            for statement in tree.body
            if isinstance(statement, ast.Assign | ast.AnnAssign)
            and any(isinstance(target, ast.Name) and target.id == "__all__" for target in (statement.targets if isinstance(statement, ast.Assign) else (statement.target,)))
            and isinstance(statement.value, ast.List | ast.Tuple)
            for item in statement.value.elts
            if isinstance(item, ast.Constant) and isinstance(item.value, str)
        )
        for module, tree in trees.items()
    }
    statements = tuple(
        (module, alias, correct_relative_import(module, found.level, found.module or "", is_init_file(paths[module]))[0] if isinstance(found, ast.ImportFrom) else "")
        for module, parts in nodes.items()
        for found in parts
        if isinstance(found, ast.Import | ast.ImportFrom)
        for alias in found.names
    )
    imports = tuple((module, source, alias.name) for module, alias, source in statements if source in trees)
    bindings = _grouped(
        (
            (module, alias.asname or (alias.name if source else alias.name.partition(".")[0])),
            f"{source}.{alias.name}" if source else alias.name if alias.asname is not None else alias.name.partition(".")[0],
        )
        for module, alias, source in statements
    )
    literals = tuple(part.value for parts in nodes.values() for part in parts if isinstance(part, ast.Constant) and isinstance(part.value, str))
    qualified = frozenset(
        (source, tail.partition(".")[0])
        for module, parts in nodes.items()
        for head, _, suffix in (_dotted(read).partition(".") for read in parts if isinstance(read, ast.Attribute))
        for target in bindings.get((module, head), ())
        for reached in (split_target(trees, f"{target}.{suffix}"),)
        if reached is not None
        for source, tail in (reached,)
        if source != module
    )
    return Project(
        modules=frozenset(trees),
        loads=MappingProxyType(Counter((module, read.id) for module, parts in nodes.items() for read in parts if isinstance(read, ast.Name) and isinstance(read.ctx, ast.Load))),
        annotations=MappingProxyType(
            _grouped(
                ((f"{module}.{statement.name}", use.id), use.lineno)
                for module, tree in trees.items()
                for statement in tree.body
                if isinstance(statement, ast.ClassDef)
                for use in chain.from_iterable(map(_loads, statement.body))
            )
        ),
        imported=qualified | frozenset((source, name) for module, source, name in imports if module != source),
        public=frozenset((
            *chain.from_iterable(map(_entries, roots)),
            *((module, name) for module, names in exports.items() if not any(part.startswith("_") for part in module.split(".")) for name in names),
            *((source, name) for literal in literals for source, colon, name in (literal.partition(":"),) if colon and source in trees),
            *(
                key
                for module, source, name in imports
                if is_init_file(paths[module])
                for key in ((source, name), *((f"{source}.{name}", exported) for exported in exports.get(f"{source}.{name}", ())))
            ),
        )),
        members=MappingProxyType({name: frozenset(readers) for name, readers in _grouped((name, module) for module, parts in nodes.items() for name in members(parts)).items()}),
        spelled=frozenset(literal.rpartition(".")[2] for literal in literals),
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("Project", "project")
