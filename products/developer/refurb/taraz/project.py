"""Reads of module names and class members across the files of one project, from source text a typed tree leaves out."""

import ast
from collections import Counter
from collections.abc import Iterator, Mapping
from functools import lru_cache
from io import StringIO
from itertools import chain
from pathlib import Path
from types import MappingProxyType

from expression import fst, snd
from expression.extra.result import catch
from more_itertools import map_reduce
import msgspec
from mypy.build import default_data_dir
from mypy.main import process_options
from mypy.modulefinder import compute_search_paths, FindModuleCache, is_init_file
from mypy.nodes import MypyFile
from mypy.util import correct_relative_import, split_target

from refurb_taraz.edits import dotted

# --- [TYPES] ----------------------------------------------------------------------------


class Project(msgspec.Struct, frozen=True, kw_only=True):
    """Names files load, import, and publish, each keyed by its module or class and its own name, and the names strings spell, whose readers no tree resolves.

    `modules` maps each name an import gives a file of the project, its installed path included, to the module mypy checks the file as.
    """

    modules: Mapping[str, str]
    loads: Mapping[tuple[str, str], int]
    annotations: Mapping[tuple[str, str], tuple[int, ...]]
    imported: frozenset[tuple[str, str]]
    public: frozenset[tuple[str, str]]
    members: Mapping[str, frozenset[str]]
    spelled: frozenset[str]


class _Table(msgspec.Struct, frozen=True, rename="kebab"):
    """`[project]` table of a manifest, as far as its commands go."""

    scripts: Mapping[str, str] = MappingProxyType({})
    gui_scripts: Mapping[str, str] = MappingProxyType({})
    entry_points: Mapping[str, Mapping[str, str]] = MappingProxyType({})


class _Manifest(msgspec.Struct, frozen=True, rename="kebab"):
    """`pyproject.toml` document."""

    project: _Table = _Table()

    @property
    def entries(self) -> Iterator[str]:
        """Object references the manifest starts as commands and entry points."""
        return chain.from_iterable(group.values() for group in (self.project.scripts, self.project.gui_scripts, *self.project.entry_points.values()))


# --- [OPERATIONS] -----------------------------------------------------------------------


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


@catch(exception=SyntaxError)
def _expression(text: str, /) -> ast.expr:
    return ast.parse(text, mode="eval").body


def _quoted(node: ast.AST, /) -> Iterator[ast.expr]:
    """Expressions the quoted parts of a node's annotation state, less the values of `Literal` and what `Annotated` holds beside its type."""

    def stated(part: ast.AST) -> Iterator[ast.expr]:
        match part:
            case ast.Constant(value=str(text)):
                return chain.from_iterable((held, *stated(held)) for held in _expression(text).to_option().to_list())
            case ast.Subscript(value=ast.Name(id="Literal") | ast.Attribute(attr="Literal")):
                return iter(())
            case ast.Subscript(value=ast.Name(id="Annotated") | ast.Attribute(attr="Annotated"), slice=ast.Tuple(elts=[held, *_])):
                return stated(held)
            case _:
                return chain.from_iterable(map(stated, ast.iter_child_nodes(part)))

    match node:
        case ast.AnnAssign(annotation=part) | ast.arg(annotation=ast.expr() as part) | ast.FunctionDef(returns=ast.expr() as part) | ast.AsyncFunctionDef(returns=ast.expr() as part):
            return stated(part)
        case _:
            return iter(())


def _entries(roots: tuple[Path, ...], /) -> Iterator[str]:
    """Object references from each distinct nearest project manifest."""
    folders = dict.fromkeys(root.parent if root.is_file() else root for root in roots)
    manifests = dict.fromkeys(next((path for above in (folder, *folder.parents) if (path := above / "pyproject.toml").is_file()), None) for folder in folders)
    return (
        entry for manifest in filter(None, manifests) for raw in catch(Path.read_bytes, exception=OSError)(manifest).to_option().to_list() for entry in msgspec.toml.decode(raw, type=_Manifest).entries
    )


@lru_cache(maxsize=1)
def project(_build: MypyFile | None, roots: tuple[Path, ...], options: tuple[str, ...], /) -> Project:
    """Reads the files under the roots of a project, once per build."""

    def members(nodes: tuple[ast.AST, ...]) -> Iterator[str]:
        """Members read past a method's own receiver."""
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
        return (read.attr for read in nodes if isinstance(read, ast.Attribute) and read not in own)

    sources, configured = process_options(
        [*map(str, roots), *options, "--exclude", r".*\.pyi", "--explicit-package-bases", "--namespace-packages", "--allow-redefinition", "--follow-untyped-imports"],
        stdout=StringIO(),
        stderr=StringIO(),
    )
    paths = {source.module: source.path for source in sources if source.path is not None}
    trees = {module: ast.parse(Path(path).read_bytes()) for module, path in paths.items()}
    nodes = {module: tuple(chain.from_iterable((part, *chain.from_iterable(map(ast.walk, _quoted(part)))) for part in ast.walk(tree))) for module, tree in trees.items()}
    exports = {
        module: tuple(
            item.value
            for statement in tree.body
            if isinstance(statement, ast.Assign | ast.AnnAssign | ast.AugAssign)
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
    literals = tuple(part.value for parts in nodes.values() for part in parts if isinstance(part, ast.Constant) and isinstance(part.value, str))
    references = tuple(
        (source, name.partition(".")[0])
        for reference in chain(_entries(roots), literals)
        for source, colon, name in (reference.partition(":"),)
        if colon and all(map(str.isidentifier, source.split(".")))
    )
    names = {name for _, alias, source in statements for name in ((source, f"{source}.{alias.name}") if source else (alias.name,))} | {source for source, _ in references}
    finder = FindModuleCache(compute_search_paths(sources, configured, default_data_dir()), None, configured)
    files = {Path(path).resolve().with_suffix(""): module for module, path in paths.items()}
    modules = {module: module for module in trees} | {
        name: files[file]
        for name in names - trees.keys()
        for found in (finder.find_module(name.removeprefix("__main__").removeprefix("."), fast_path=True),)
        if isinstance(found, str)
        for file in (Path(found).resolve().with_suffix(""),)
        if file in files
    }
    imports = tuple((module, modules[source], alias.name, modules.get(f"{source}.{alias.name}", "")) for module, alias, source in statements if source in modules)
    bindings = map_reduce(
        (
            ((module, alias.asname or name), f"{source}.{name}" if source else name)
            for module, alias, source in statements
            for name in (alias.name if source or alias.asname is not None else alias.name.partition(".")[0],)
        ),
        fst,
        snd,
        tuple,
    )
    qualified = frozenset(
        (modules[source], tail.partition(".")[0])
        for module, parts in nodes.items()
        for head, _, suffix in (dotted(read, context=ast.Load).partition(".") for read in parts if isinstance(read, ast.Attribute))
        for target in bindings.get((module, head), ())
        for reached in (split_target(modules, f"{target}.{suffix}"),)
        if reached is not None
        for source, tail in (reached,)
        if modules[source] != module
    )
    return Project(
        modules=MappingProxyType(modules),
        loads=MappingProxyType(Counter((module, read.id) for module, parts in nodes.items() for read in parts if isinstance(read, ast.Name) and isinstance(read.ctx, ast.Load))),
        annotations=MappingProxyType(
            map_reduce(
                (
                    ((f"{module}.{statement.name}", use.id), use.lineno)
                    for module, tree in trees.items()
                    for statement in tree.body
                    if isinstance(statement, ast.ClassDef)
                    for use in chain.from_iterable(map(_loads, statement.body))
                ),
                fst,
                snd,
                tuple,
            )
        ),
        imported=qualified | frozenset((source, name) for module, source, name, _ in imports if module != source),
        public=frozenset((
            *((modules[source], name) for source, name in references if source in modules),
            *((module, name) for module, names in exports.items() if not any(part.startswith("_") for part in module.split(".")) for name in names),
            *(key for module, source, name, submodule in imports if is_init_file(paths[module]) for key in ((source, name), *((submodule, exported) for exported in exports.get(submodule, ())))),
        )),
        members=MappingProxyType(map_reduce(((name, module) for module, parts in nodes.items() for name in members(parts)), fst, snd, frozenset)),
        spelled=frozenset(literal.rpartition(".")[2] for literal in literals),
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("Project", "project")
