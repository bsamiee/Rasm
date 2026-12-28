"""Generate stubs for each native imaging library the build environment holds."""

from abc import ABCMeta
from collections.abc import Iterator, Mapping
from contextlib import ExitStack
from dataclasses import replace
from functools import reduce
from importlib import import_module, metadata
from importlib.resources import files
from importlib.util import find_spec
from itertools import accumulate, takewhile
from pathlib import Path
import re
from tempfile import TemporaryDirectory
from types import MappingProxyType, ModuleType
from typing import override

from hatchling.builders.config import BuilderConfig
from hatchling.builders.hooks.plugin.interface import BuildHookInterface
from packaging.tags import interpreter_name, interpreter_version, Tag
from pybind11_stubgen import arg_parser, CLIArgs, run, stub_parser_from_args
from pybind11_stubgen.parser.interface import IParser
from pybind11_stubgen.parser.mixins.fix import FixMissingImports, RewritePybind11EnumValueRepr
from pybind11_stubgen.parser.mixins.parse import ExtractSignaturesFromPybind11Docstrings
from pybind11_stubgen.printer import Printer
from pybind11_stubgen.structs import Argument, Function, InvalidExpression, Module, QualifiedName, ResolvedType, Value
from pybind11_stubgen.writer import Writer

# --- [VALUES] ---------------------------------------------------------------------------

_SIGNATURE_TOKENS = re.compile(
    r"""
    (?P<quote>['"])(?:\\.?|(?!(?P=quote)).)*+(?:(?P=quote)|\Z)
    | (?P<opening>[(\[{])
    | (?P<closing>[)\]}])
    | (?P<default>(?<![!<>=])=\s*+)(?=<)
    """,
    re.DOTALL | re.VERBOSE,
)
_ANGLE_BRACKETS = re.compile(r"[<>]")
_NULLABLE_RETURN = re.compile(
    r"""
    _?(?:find|get)(?!(?:Self|Root|Document|ZeroImage)$)
    | (?:addInputFromNodeDef|addInterfaceName|bakeMaterialToDoc|connectsToWorldSpaceNode|createValueFromStrings|generateBitangents|generateTangents|loadImage)$
    """,
    re.VERBOSE,
)

# --- [TYPES] ----------------------------------------------------------------------------


class BindingSignatures(FixMissingImports, RewritePybind11EnumValueRepr, ExtractSignaturesFromPybind11Docstrings):
    """Recover annotations and defaults omitted from pybind11's Python signatures."""

    _module: ModuleType | None = None
    _bindings: tuple[ModuleType, ...] = ()
    _namespace: str | None = None
    _nullable: tuple[type, ...] = ()
    _returns: Mapping[str, str] = MappingProxyType({})

    @override
    def handle_module(self, path: QualifiedName, module: ModuleType) -> Module | None:
        previous, self._module = self._module, module
        try:
            return super().handle_module(path, module)
        finally:
            self._module = previous

    @override
    def handle_type(self, type_: type) -> QualifiedName:
        name = super().handle_type(type_)
        shadowed = self._module is not None and type_.__module__ == "builtins" and len(name) == 1 and getattr(self._module, name[0], type_) is not type_
        match self.parse_annotation_str(f"builtins.{name}") if shadowed else None:
            case ResolvedType(name=qualified):
                return qualified
            case _:
                return name

    @override
    def handle_function(self, path: QualifiedName, func: object) -> list[Function]:
        def is_nullable(name: str, /) -> bool:
            candidates = (vars(binding).get(name) for binding in self._bindings)
            return any(isinstance(candidate, type) and issubclass(candidate, self._nullable) for candidate in candidates)

        def annotated(signature: Function, /) -> Function:
            match signature:
                case Function(returns=returned) if stated is not None and str(returned or stated) != "None":
                    return replace(signature, returns=self.parse_annotation_str(stated))
                case Function(returns=ResolvedType(name=name, parameters=None) as result) if _NULLABLE_RETURN.match(path[-1]) and is_nullable(name[-1]):
                    return replace(signature, returns=ResolvedType(name=QualifiedName.from_str("typing.Optional"), parameters=[result]))
                case _:
                    return signature

        stated = self._returns.get(".".join(tuple(filter(None, path))[-2:]))
        return list(map(annotated, super().handle_function(path, func)))

    @override
    def parse_type_str(self, annotation_str: str) -> ResolvedType | InvalidExpression | Value:
        def member_at(owner: object, parts: tuple[str, ...], /) -> object:
            return reduce(lambda parent, part: getattr(parent, part, None), parts, owner)

        parts = annotation_str.strip().split("::")
        match self._module, parts:
            case ModuleType() as module, [namespace, head, *tail] if all(part.isidentifier() for part in parts):
                modules = (module, *self._bindings) if namespace == self._namespace else (module,)
                candidates = (member for binding in modules for name in (head, f"Py{head}") if isinstance(member := member_at(binding, (name, *tail)), type) and member.__module__ == binding.__name__)
                if (bound := next(candidates, None)) is not None:
                    return ResolvedType(name=self.handle_type(bound))
                opaque_type = namespace == self._namespace or module.__name__ == "OpenEXR"
            case _, [opaque]:
                opaque_type = self._namespace is not None and opaque.startswith("objc_object<") and opaque.endswith(">")
            case _:
                opaque_type = False
        return self.parse_annotation_str("typing.Never") if opaque_type else super().parse_type_str(annotation_str)

    @override
    def parse_args_str(self, args_str: str) -> list[Argument]:
        return super().parse_args_str(scrub_opaque_defaults(self._pybind11_enum_pattern, args_str))


class StubPrinter(Printer):
    """Print signatures that preserve keyword-only defaults."""

    @override
    def print_function(self, func: Function) -> list[str]:
        positional = takewhile(lambda arg: not (arg.kw_only or arg.variadic or arg.kw_variadic), func.args)
        required = max((index for index, arg in enumerate(positional) if arg.default is None), default=0)
        args = [*(replace(arg, default=None) for arg in func.args[:required]), *func.args[required:]]
        return super().print_function(replace(func, args=args))


# --- [OPERATIONS] -----------------------------------------------------------------------


def scrub_opaque_defaults(enum: re.Pattern[str], args: str, /) -> str:
    """Replace opaque pybind11 default values with ellipses before splitting arguments."""

    def chunks() -> Iterator[str]:
        cursor = copied = depth = 0
        while token := _SIGNATURE_TOKENS.search(args, cursor):
            cursor = token.end()
            depth = max(0, depth + (token.lastgroup == "opening") - (token.lastgroup == "closing"))
            if depth or token.lastgroup != "default":
                continue
            brackets = _ANGLE_BRACKETS.finditer(args, cursor + 1)
            balances = accumulate(brackets, lambda state, bracket: (state[0] + (1 if bracket[0] == "<" else -1), bracket.end()), initial=(1, cursor))
            end = next((offset for balance, offset in balances if balance == 0), None)
            if end is None:
                break
            if not enum.fullmatch(args[cursor:end]):
                yield args[copied:cursor]
                yield "..."
                copied = end
            cursor = end
        yield args[copied:]

    return "".join(chunks())


def bound_parser(args: CLIArgs, bindings: tuple[ModuleType, ...] = (), namespace: str | None = None, nullable: tuple[type, ...] = (), returns: Mapping[str, str] = MappingProxyType({})) -> IParser:
    """Compose native signature handling with the generator's parser, lookups of `nullable` classes answering None too and `returns` typing members by `Class.member`."""
    parser = stub_parser_from_args(args)
    parser.__class__ = ABCMeta(BindingSignatures.__name__, (BindingSignatures, type(parser)), {"_bindings": bindings, "_namespace": namespace, "_nullable": nullable, "_returns": returns})
    return parser


def generate(
    destination: Path, *bindings: ModuleType, options: tuple[str, ...] = (), namespace: str | None = None, nullable: tuple[type, ...] = (), returns: Mapping[str, str] = MappingProxyType({})
) -> None:
    """Write a stub package for native modules."""
    args = arg_parser().parse_args(("--root-suffix=-stubs", *options, *(module.__name__ for module in bindings)), namespace=CLIArgs())
    parser = bound_parser(args, bindings, namespace, nullable, returns)
    run(parser, StubPrinter(invalid_expr_as_ellipses=True), args.module_names, str(destination), args.root_suffix, args.dry_run, Writer(stub_ext=args.stub_extension))


def write_partial(destination: Path, package: str, modules: Mapping[str, str], /) -> None:
    """Write modules as a partial stub package over the types `package` already has."""
    target = destination / f"{package}-stubs"
    target.mkdir(exist_ok=True)
    for name, body in {"py.typed": "partial\n", **modules}.items():
        (target / name).write_text(body, encoding="utf-8")


# --- [LIBRARIES]


def exr_stubs(destination: Path, module: ModuleType, /) -> None:
    """Type OpenEXR, whose binding names its containers without their elements."""
    channels, header = f"dict[str, {module.__name__}.Channel]", "dict[str, typing.Any]"
    returns = {
        "File.__enter__": f"{module.__name__}.File",
        "File.parts": f"list[{module.__name__}.Part]",
        "File.channels": channels,
        "File.header": header,
        "Part.channels": channels,
        "Part.header": header,
    }
    generate(destination, module, returns=returns)


def color_stubs(destination: Path, module: ModuleType, /) -> None:
    """Type OpenColorIO, whose lookups answer None for a name the config lacks and for a direction left unset."""
    generate(
        destination,
        module,
        options=(f"--enum-class-locations=.*:{module.GradingStyle.__module__}",),
        nullable=(module.ColorSpace, module.Look, module.NamedTransform, module.PyConfigIOProxy, module.Transform, module.ViewTransform),
    )


def material_stubs(destination: Path, package: ModuleType, /) -> None:
    """Type MaterialX's native modules beside the Python ones it ships."""
    renderer = f"{package.__name__}.PyMaterialXRenderMsl"
    bindings = (
        *(import_module(f".{member}", package.__name__) for member in ("PyMaterialXCore", "PyMaterialXFormat", "PyMaterialXGenShader", "PyMaterialXGenMsl", "PyMaterialXRender")),
        *((import_module(renderer),) if find_spec(renderer) is not None else ()),
    )
    core, _, shading, _, render, *_ = bindings
    enums = tuple(
        f"--enum-class-locations=^{re.escape(member.__qualname__)}$:{module.__name__}"
        for module in bindings
        for member in vars(module).values()
        if isinstance(member, type) and member.__module__ == module.__name__ and hasattr(member, "__members__")
    )
    generate(
        destination,
        *bindings,
        options=enums,
        namespace=f"{package.__name__}_v{metadata.version(package.__name__).replace('.', '_')}",
        nullable=(
            core.Element,
            core.StringResolver,
            core.UnitConverter,
            core.UnitConverterRegistry,
            core.Value,
            shading.ColorManagementSystem,
            shading.Shader,
            shading.ShaderPort,
            shading.UnitSystem,
            render.Image,
            render.Mesh,
            render.MeshStream,
        ),
        returns={"ValueElement.getValue": "builtins.object"},
    )
    write_partial(destination, package.__name__, {})


def denoising_stubs(destination: Path, package: ModuleType, /) -> None:
    """Split the native buffer view's optional dtype before required shape into both legal call forms."""
    source = next(path for path in files(package).iterdir() if path.name.endswith(".pyi"))
    signature = re.compile(r"^( +)(def view\(self, dtype: str)( = [^,]+), (shape: .+?:)$", re.MULTILINE)
    body = signature.sub(r"\1@overload\n\1\2, \4 ...\n\n\1@overload\n\1\2\3, *, \4", source.read_text(encoding="utf-8"))
    write_partial(destination, package.__name__, {source.name: "from typing import overload\n" + body})


def dtype_stubs(destination: Path, package: ModuleType, /) -> None:
    """Qualify the builtin `type` in NumPy's dtype classes, whose own `type` property shadows it in releases that leave it bare."""
    source = files(package).joinpath("__init__.pyi")
    given = source.read_text(encoding="utf-8")
    owners = re.compile(r"^class (?:_DTypeMeta|dtype)\b.*?(?=^\S)", re.DOTALL | re.MULTILINE)
    bare = re.compile(r"#.*|(?<![\w.])type(?=\[)")
    qualified = owners.sub(lambda owner: bare.sub(lambda found: "builtins.type" if found[0] == "type" else found[0], owner[0]), given)
    if qualified != given:
        write_partial(destination, package.__name__, {source.name: qualified})


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


class StubsHook(BuildHookInterface[BuilderConfig]):
    """Include the generated stub packages in standard and editable wheels."""

    @override
    def initialize(self, version: str, build_data: dict[str, object]) -> None:
        writers = {"OpenEXR": exr_stubs, "PyOpenColorIO": color_stubs, "MaterialX": material_stubs, "mitsuba_oidn": denoising_stubs, "numpy": dtype_stubs}
        with ExitStack() as scope:
            generated = Path(scope.enter_context(TemporaryDirectory()))
            for name in filter(find_spec, writers):
                writers[name](generated, import_module(name))
            build_data["tag"] = str(Tag(f"{interpreter_name()}{interpreter_version()}", "none", "any"))
            placed = {str(root): root.name for root in generated.iterdir()}
            build_data.update(force_include=placed, force_include_editable=placed)
            self.generated = scope.pop_all()

    @override
    def finalize(self, version: str, build_data: dict[str, object], artifact_path: str) -> None:
        self.generated.close()
