"""Generate stubs for the native imaging libraries installed for this interpreter."""

from abc import ABCMeta
from collections.abc import Iterator
from contextlib import ExitStack
from dataclasses import replace
from importlib import import_module
from importlib.resources import files
from itertools import accumulate, takewhile
from pathlib import Path
import re
import sys
from tempfile import TemporaryDirectory
from types import ModuleType
from typing import override

from hatchling.builders.config import BuilderConfig
from hatchling.builders.hooks.plugin.interface import BuildHookInterface
from packaging.tags import interpreter_name, interpreter_version, Tag
from pybind11_stubgen import arg_parser, CLIArgs, run, stub_parser_from_args
from pybind11_stubgen.parser.mixins.fix import FixMissingImports, RewritePybind11EnumValueRepr
from pybind11_stubgen.parser.mixins.parse import ExtractSignaturesFromPybind11Docstrings
from pybind11_stubgen.printer import Printer
from pybind11_stubgen.structs import Argument, Function, InvalidExpression, Module, QualifiedName, ResolvedType, Value
from pybind11_stubgen.writer import Writer

# --- [OPERATIONS] -----------------------------------------------------------------------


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


def scrub_opaque_defaults(enum: re.Pattern[str], args: str, /) -> str:
    """Replace opaque pybind11 default values with ellipses before splitting arguments."""

    def chunks() -> Iterator[str]:
        cursor = copied = depth = 0
        while token := _SIGNATURE_TOKENS.search(args, cursor):
            cursor = token.end()
            match token.lastgroup:
                case "opening":
                    depth += 1
                case "closing":
                    depth = max(0, depth - 1)
                case "default" if depth == 0:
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


# --- [PARSERS] --------------------------------------------------------------------------


class BindingSignatures(FixMissingImports, RewritePybind11EnumValueRepr, ExtractSignaturesFromPybind11Docstrings):
    """Recover annotations and defaults omitted from pybind11's Python signatures."""

    _module: ModuleType | None = None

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
    def parse_type_str(self, annotation_str: str) -> ResolvedType | InvalidExpression | Value:
        parts = annotation_str.strip().split("::")
        match self._module, parts:
            case module, [_, *_, name] if module is not None and all(part.isidentifier() for part in parts):
                candidates = (member for candidate in (name, f"Py{name}") if isinstance(member := getattr(module, candidate, None), type) and member.__module__ == module.__name__)
                match next(candidates, None):
                    case type() as bound:
                        return ResolvedType(name=self.handle_type(bound))
                    case None if module.__name__ == "OpenEXR":
                        return self.parse_annotation_str("typing.Never")
        return super().parse_type_str(annotation_str)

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


# --- [COMPOSITION] ----------------------------------------------------------------------


def bound_parser(args: CLIArgs) -> BindingSignatures:
    """Compose native signature handling with the generator's standard parser."""
    parser = ABCMeta(BindingSignatures.__name__, (BindingSignatures, type(stub_parser_from_args(args))), {})
    bound: BindingSignatures = parser()
    bound.set_pybind11_enum_locations(dict(args.enum_class_locations))
    return bound


def denoising(destination: Path) -> None:
    """Split the native buffer view's optional dtype before required shape into both legal call forms."""
    package = "mitsuba_oidn"
    target = destination / f"{package}-stubs"
    target.mkdir()
    (target / "py.typed").write_text("partial\n", encoding="utf-8")
    source = next(path for path in files(package).iterdir() if path.name.endswith(".pyi"))
    signature = re.compile(r"^( +)(def view\(self, dtype: str)( = [^,]+), (shape: .+?:)$", re.MULTILINE)
    body = signature.sub(r"\1@overload\n\1\2, \4 ...\n\n\1@overload\n\1\2\3, *, \4", source.read_text(encoding="utf-8"))
    (target / source.name).write_text("from typing import overload\n" + body, encoding="utf-8")


class StubsHook(BuildHookInterface[BuilderConfig]):
    """Include the generated stub package in standard and editable wheels."""

    @override
    def initialize(self, version: str, build_data: dict[str, object]) -> None:
        with ExitStack() as scope:
            generated = Path(scope.enter_context(TemporaryDirectory()))

            def generate(module: str, *options: str) -> None:
                args = arg_parser().parse_args((module, "--root-suffix=-stubs", *options), namespace=CLIArgs())
                run(bound_parser(args), StubPrinter(invalid_expr_as_ellipses=True), args.module_names, str(generated), args.root_suffix, args.dry_run, Writer(stub_ext=args.stub_extension))

            generate("OpenEXR")
            if sys.version_info[:2] == (3, 13):
                module = import_module("PyOpenColorIO")
                generate(module.__name__, f"--enum-class-locations=.*:{module.GradingStyle.__module__}")
                denoising(generated)
            build_data["tag"] = str(Tag(f"{interpreter_name()}{interpreter_version()}", "none", "any"))
            placed = {str(root): root.name for root in generated.iterdir()}
            build_data.update(force_include=placed, force_include_editable=placed)
            self.generated = scope.pop_all()

    @override
    def finalize(self, version: str, build_data: dict[str, object], artifact_path: str) -> None:
        self.generated.close()
