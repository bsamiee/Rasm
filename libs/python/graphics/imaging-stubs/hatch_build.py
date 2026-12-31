"""Generate stubs for each native imaging library the build environment holds."""

from abc import ABCMeta
import ast
from collections.abc import Iterator, Mapping
from contextlib import ExitStack
from dataclasses import replace
from functools import reduce
from importlib import import_module, metadata
from importlib.resources import files
from importlib.util import find_spec
from itertools import accumulate, chain, takewhile
from pathlib import Path
from pkgutil import iter_modules
import re
from tempfile import TemporaryDirectory
from textwrap import dedent
from types import ModuleType
from typing import override

from hatchling.builders.config import BuilderConfig
from hatchling.builders.hooks.plugin.interface import BuildHookInterface
from packaging.tags import interpreter_name, interpreter_version, Tag
from pybind11_stubgen import arg_parser, CLIArgs, run, stub_parser_from_args
from pybind11_stubgen.parser.mixins.fix import FixMissingImports, RewritePybind11EnumValueRepr
from pybind11_stubgen.parser.mixins.parse import ExtractSignaturesFromPybind11Docstrings
from pybind11_stubgen.printer import Printer
from pybind11_stubgen.structs import Annotation, Argument, Function, InvalidExpression, Module, QualifiedName, ResolvedType, Value
from pybind11_stubgen.writer import Writer

# --- [VALUES] ---------------------------------------------------------------------------

_NULLABLE_RETURN = re.compile(
    r"""
    _?(?:find|get)(?!(?:Self|Root|Document|ZeroImage)$)
    | (?:addInputFromNodeDef|addInterfaceName|bakeMaterialToDoc|connectsToWorldSpaceNode|createValueFromStrings|generateBitangents|generateTangents|loadImage)$
    """,
    re.VERBOSE,
)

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
_PATH_PARAMETER = re.compile(r"(?<!self)(: (?:[\w.]+\[)?File(?:Search)?Path)(?=[],) ])")

# --- [TYPES] ----------------------------------------------------------------------------


class BindingSignatures(FixMissingImports, RewritePybind11EnumValueRepr, ExtractSignaturesFromPybind11Docstrings):
    """Recover annotations and defaults omitted from pybind11's Python signatures, and require every argument that a required one follows."""

    _module: ModuleType | None = None
    _bindings: tuple[ModuleType, ...] = ()
    _namespace: str | None = None
    _nullable: tuple[type, ...] = ()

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

        def optional(annotation: Annotation, /) -> ResolvedType:
            return ResolvedType(name=QualifiedName.from_str("typing.Optional"), parameters=[annotation])

        def annotated(signature: Function, /) -> Function:
            positional = takewhile(lambda arg: not (arg.kw_only or arg.variadic or arg.kw_variadic), signature.args)
            required = max((index for index, arg in enumerate(positional) if arg.default is None), default=0)
            args = [
                replace(
                    arg,
                    annotation=optional(arg.annotation) if arg.annotation is not None and arg.default is not None and str(arg.default) == "None" else arg.annotation,
                    default=arg.default if index >= required else None,
                )
                for index, arg in enumerate(signature.args)
            ]
            match signature.returns:
                case ResolvedType(name=name, parameters=None) as result if _NULLABLE_RETURN.match(path[-1]) and is_nullable(name[-1]):
                    return replace(signature, args=args, returns=optional(result))
                case _:
                    return replace(signature, args=args)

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


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SIGNATURES]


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


def restated(stub: str, signatures: str, /) -> str:
    """Returns a stub whose functions take the parameters and results stated for them, raising `KeyError` for one the stub lacks."""

    def functions(tree: ast.Module, /) -> dict[tuple[str, str, tuple[str, ...]], ast.FunctionDef]:
        owners = (("", tree.body), *((node.name, node.body) for node in tree.body if isinstance(node, ast.ClassDef)))
        return {(owner, node.name, tuple(map(ast.unparse, node.decorator_list))): node for owner, body in owners for node in body if isinstance(node, ast.FunctionDef)}

    tree = ast.parse(stub)
    held = functions(tree)
    for member, stated in functions(ast.parse(signatures)).items():
        held[member].args, held[member].returns, held[member].type_params = stated.args, stated.returns, stated.type_params
    return ast.unparse(tree)


# --- [FILES]


def generate(destination: Path, *bindings: ModuleType, options: tuple[str, ...] = (), namespace: str | None = None, nullable: tuple[type, ...] = ()) -> None:
    """Write a stub package for native modules, reading their signatures before the generator's own parser does, lookups of `nullable` classes answering None too."""
    args = arg_parser().parse_args(("--root-suffix=-stubs", *options, *(module.__name__ for module in bindings)), namespace=CLIArgs())
    parser = stub_parser_from_args(args)
    parser.__class__ = ABCMeta(BindingSignatures.__name__, (BindingSignatures, type(parser)), {"_bindings": bindings, "_namespace": namespace, "_nullable": nullable})
    run(parser, Printer(invalid_expr_as_ellipses=True), args.module_names, str(destination), args.root_suffix, args.dry_run, Writer(stub_ext=args.stub_extension))


def write_partial(destination: Path, package: str, modules: Mapping[str, str], /) -> None:
    """Write modules as a partial stub package over the types `package` already has."""
    target = destination / f"{package}-stubs"
    target.mkdir(exist_ok=True)
    for name, body in {"py.typed": "partial\n", **modules}.items():
        (target / name).write_text(body, encoding="utf-8")


# --- [LIBRARIES]


def exr_stubs(destination: Path, module: ModuleType, /) -> None:
    """Type OpenEXR, whose binding names its containers without their elements."""
    generate(destination, module)
    stub = destination / f"{module.__name__}-stubs" / "__init__.pyi"
    planes = "dict[str, Channel] | dict[str, numpy.ndarray] | dict[str, Channel | numpy.ndarray]"
    given = stub.read_text(encoding="utf-8").replace("header: dict, channels: dict", f"header: dict[str, typing.Any], channels: {planes}").replace("parts: list", "parts: list[Part]")
    signatures = dedent("""\
        class Part:
            @property
            def channels(self) -> dict[str, Channel]: ...
            @property
            def header(self) -> dict[str, typing.Any]: ...

        class File:
            def __enter__(self) -> File: ...
            def channels(self, part_index: typing.SupportsIndex = 0) -> dict[str, Channel]: ...
            def header(self, part_index: typing.SupportsIndex = 0) -> dict[str, typing.Any]: ...
            @property
            def parts(self) -> list[Part]: ...

        def isOpenExrFile(filename: str, /) -> bool: ...
    """)
    stub.write_text(restated(given, signatures), encoding="utf-8")


def color_stubs(destination: Path, package: ModuleType, /) -> None:
    """Type OpenColorIO, whose lookups answer None for a name the config lacks and for a transform or config left unset."""
    module = package.GradingStyle.__module__
    held = (package.ColorSpace, package.Config, package.ConfigMergingParameters, package.Look, package.NamedTransform, package.PyConfigIOProxy, package.Transform, package.ViewTransform)
    generate(destination, package, options=(f"--enum-class-locations=.*:{module}",), nullable=held)
    stub = destination.joinpath(f"{package.__name__}-stubs", *module.split(".")[1:], "__init__.pyi")
    signatures = dedent("""\
        class ColorSpaceMenuParameters:
            def getConfig(self) -> Config: ...
    """)
    stub.write_text(restated(stub.read_text(encoding="utf-8"), signatures), encoding="utf-8")


def material_stubs(destination: Path, package: ModuleType, /) -> None:
    """Type MaterialX's native modules, the methods its Python layer adds to them, and the package itself."""

    def loaded(name: str, /) -> Iterator[ModuleType]:
        """Yields a native module, none where this host lacks a graphics library the module links."""
        try:
            yield import_module(f"{package.__name__}.{name}")
        except ImportError:
            return

    bindings = tuple(chain.from_iterable(loaded(found.name) for found in iter_modules(package.__path__) if found.name.startswith("PyMaterialX")))
    core, shading, render = (import_module(f"{package.__name__}.PyMaterialX{part}") for part in ("Core", "GenShader", "Render"))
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
    )
    stubs = destination / f"{package.__name__}-stubs"
    modules = {part: (stubs / f"PyMaterialX{part}.pyi").read_text(encoding="utf-8") for part in ("Core", "Format")}
    exports = {
        part: tuple(map(str, ast.literal_eval(node.value)))
        for part, source in modules.items()
        for node in ast.parse(source).body
        if isinstance(node, ast.AnnAssign) and isinstance(node.target, ast.Name) and node.target.id == "__all__" and node.value is not None
    }
    children = " | ".join(name.removeprefix("_addChild") for name in vars(core.Element) if name.startswith("_addChild"))
    values = " | ".join((*(kind.__name__ for kind in vars(import_module(f"{package.__name__}.datatype"))["_typeToName"]), "list[typing.Any]", "tuple[typing.Any, ...]"))
    signatures = dedent(f"""\
        class Element:
            def addChild(self, elementClass: typing.Never, name: str, typeString: str = "") -> typing.Never: ...
            def getChild(self, name: str | None) -> Element | None: ...
            def getChildOfType[E: {children}](self, elementClass: type[E], name: str) -> E | None: ...
            def getChildrenOfType[E: {children}](self, elementClass: type[E]) -> list[E]: ...
            def isA(self, elementClass: type[Element], category: str = "") -> bool: ...
            def removeChildOfType(self, elementClass: type[{children}], name: str) -> None: ...

        class ValueElement:
            def getDefaultValue(self) -> object: ...
            def getValue(self) -> object: ...
            def setValue(self, value: {values}, typeString: str = "") -> None: ...

        class InterfaceElement:
            def getInputValue(self, name: str, target: str = "") -> object: ...
            def setInputValue(self, name: str, value: {values}, typeString: str = "") -> Input: ...

        class PropertySet:
            def getPropertyValue(self, name: str, target: str = "") -> object: ...
            def setPropertyValue(self, name: str, value: {values}, typeString: str = "") -> Property: ...

        class GeomInfo:
            def setGeomPropValue(self, name: str, value: {values}, typeString: str = "") -> GeomProp: ...
    """)
    wrappers = dedent("""\
        __version__: str
        readFromXmlFile = readFromXmlFileBase

        def createValueFromStrings(valueString: str, typeString: str) -> object: ...
        def getDefaultDataLibraryFolders() -> list[str]: ...
        def getDefaultDataSearchPath() -> FileSearchPath: ...
        def getTypeString(value: object) -> str | None: ...
        def getValueString(value: object) -> str | None: ...
        def isColorType(t: object) -> bool: ...
        def isColorValue(value: object) -> bool: ...
        def stringToBoolean(value: bool | str) -> bool: ...
    """)
    imports = (f"from {package.__name__}.PyMaterialX{part} import {', '.join(names)}" for part, names in exports.items())
    names = [*chain.from_iterable(exports.values()), "readFromXmlFile", *(node.name for node in ast.parse(wrappers).body if isinstance(node, ast.FunctionDef))]
    write_partial(
        destination,
        package.__name__,
        {
            "__init__.pyi": "\n".join((*imports, wrappers, f"__all__ = {names!r}\n")),
            "PyMaterialXCore.pyi": restated(modules["Core"], signatures),
            "PyMaterialXFormat.pyi": _PATH_PARAMETER.sub(r"\1 | str", modules["Format"]),
        },
    )


def denoising_stubs(destination: Path, package: ModuleType, /) -> None:
    """Type Open Image Denoise's `denoise`, name the classes its own stub calls objects, and split `view`, whose dtype can be left out before a required shape."""
    source = next(path for path in files(package).iterdir() if path.name.endswith(".pyi"))
    signature = re.compile(r"^( +)(def view\(self, dtype: str)( = [^,]+), (shape: .+?:)$", re.MULTILINE)
    given = signature.sub(r"\1@overload\n\1\2, \4 ...\n\n\1@overload\n\1\2\3, *, \4", source.read_text(encoding="utf-8"))
    native = f"from collections.abc import Callable\nfrom typing import overload\n{given}\nclass Error(RuntimeError): ...\n"
    signatures = dedent("""\
        class Buffer:
            @property
            def device(self) -> Device: ...

        class Filter:
            @property
            def device(self) -> Device: ...
            @property
            def input_scale(self) -> float | None: ...
            @input_scale.setter
            def input_scale(self, value: float | None) -> None: ...
            def set_image(self, name: str, image: object, format: Format | None = None, width: int | None = None, height: int | None = None, byte_offset: int = 0, pixel_stride: int = 0, row_stride: int = 0) -> None: ...
            def set_progress_monitor(self, func: Callable[[float], bool] | None) -> None: ...

        def image_info(array: object) -> tuple[int, int, int, int, int, int, bool, int]: ...
    """)
    denoise = dedent("""\
        from typing import Literal

        from ._mitsuba_oidn_ext import Device, Quality

        def denoise[A](
            color: A,
            albedo: object = None,
            normal: object = None,
            *,
            hdr: bool = False,
            srgb: bool = False,
            clean_aux: bool = False,
            quality: Quality = Quality.High,
            input_scale: float | None = None,
            filter: Literal["RT", "RTLightmap"] = "RT",
            device: Device | None = None,
            output: A | None = None,
        ) -> A: ...
    """)
    write_partial(destination, package.__name__, {source.name: restated(native, signatures), "_denoise.pyi": denoise})


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


class StubsHook(BuildHookInterface[BuilderConfig]):
    """Include the generated stub packages in standard and editable wheels."""

    @override
    def initialize(self, version: str, build_data: dict[str, object]) -> None:
        writers = {"OpenEXR": exr_stubs, "PyOpenColorIO": color_stubs, "MaterialX": material_stubs, "mitsuba_oidn": denoising_stubs}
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
