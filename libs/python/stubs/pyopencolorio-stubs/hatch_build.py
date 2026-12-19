"""Generate stubs from the OpenColorIO bindings installed for the build."""

from abc import ABCMeta
from contextlib import ExitStack
from dataclasses import replace
from importlib import import_module
from itertools import accumulate, takewhile
from pathlib import Path
import re
from tempfile import TemporaryDirectory
from types import ModuleType
from typing import override

from hatchling.builders.config import BuilderConfig
from hatchling.builders.hooks.plugin.interface import BuildHookInterface
from pybind11_stubgen import arg_parser, CLIArgs, run, stub_parser_from_args
from pybind11_stubgen.parser.mixins.fix import FixMissingImports, RewritePybind11EnumValueRepr
from pybind11_stubgen.parser.mixins.parse import ExtractSignaturesFromPybind11Docstrings
from pybind11_stubgen.printer import Printer
from pybind11_stubgen.structs import Argument, Function, InvalidExpression, Module, QualifiedName, ResolvedType, Value
from pybind11_stubgen.writer import Writer

# --- [OPERATIONS] -----------------------------------------------------------------------


def scrub_opaque_defaults(enum: re.Pattern[str], args: str, /) -> str:
    """Replace opaque pybind11 default values with ellipses before splitting arguments."""

    def advance(state: tuple[str | None, bool, int], ch: str) -> tuple[str | None, bool, int]:
        match state, ch:
            case (quote, True, depth), _:
                return quote, False, depth
            case (quote, False, depth), "\\" if quote is not None:
                return quote, True, depth
            case (quote, False, depth), _ if quote is not None:
                return (None if ch == quote else quote), False, depth
            case (None, _, depth), "'" | '"':
                return ch, False, depth
            case (None, _, depth), "(" | "[" | "{":
                return None, False, depth + 1
            case (None, _, depth), ")" | "]" | "}":
                return None, False, max(0, depth - 1)
            case _:
                return state

    states = accumulate(args, advance, initial=(None, False, 0))
    start = next(
        (
            index + 1 + len(tail) - len(stripped)
            for index, (char, (quote, _, depth)) in enumerate(zip(args, states, strict=False))
            if char == "=" and quote is None and depth == 0 and (index == 0 or args[index - 1] not in "!<>=") and (tail := args[index + 1 :]) and (stripped := tail.lstrip()).startswith("<")
        ),
        None,
    )
    match start:
        case None:
            return args
        case int():
            depths = accumulate(1 if char == "<" else -1 if char == ">" else 0 for char in args[start:])
            end = next((index for index, depth in enumerate(depths, start + 1) if depth == 0), None)
            match end:
                case None:
                    return args
                case int():
                    token = args[start:end]
                    printed = token if enum.fullmatch(token) else "..."
                    return f"{args[:start]}{printed}{scrub_opaque_defaults(enum, args[end:])}"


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
                    case None:
                        pass
        return super().parse_type_str(annotation_str)

    @override
    def parse_args_str(self, args_str: str) -> list[Argument]:
        return super().parse_args_str(scrub_opaque_defaults(self._pybind11_enum_pattern, args_str))


class StubPrinter(Printer):
    """Print signatures that preserve keyword-only defaults."""

    @override
    def print_function(self, func: Function) -> list[str]:
        positional = takewhile(lambda arg: not (arg.kw_only or arg.variadic or arg.kw_variadic), func.args)
        required = max((index for index, arg in enumerate(positional) if arg.default is None), default=-1)
        args = [replace(arg, default=None) if index < required and arg.default is not None else arg for index, arg in enumerate(func.args)]
        return super().print_function(replace(func, args=args))


# --- [COMPOSITION] ----------------------------------------------------------------------


def bound_parser(args: CLIArgs) -> BindingSignatures:
    """Compose native signature handling with the generator's standard parser."""
    parser = ABCMeta(BindingSignatures.__name__, (BindingSignatures, type(stub_parser_from_args(args))), {})
    bound: BindingSignatures = parser()
    bound.set_pybind11_enum_locations(dict(args.enum_class_locations))
    return bound


class StubsHook(BuildHookInterface[BuilderConfig]):
    """Include the generated stub package in standard and editable wheels."""

    @override
    def initialize(self, version: str, build_data: dict[str, object]) -> None:
        module = import_module("PyOpenColorIO")
        args = arg_parser().parse_args((module.__name__, "--root-suffix=-stubs", f"--enum-class-locations=.*:{module.GradingStyle.__module__}"), namespace=CLIArgs())
        with ExitStack() as scope:
            generated = Path(scope.enter_context(TemporaryDirectory()))
            run(bound_parser(args), StubPrinter(invalid_expr_as_ellipses=True), args.module_names, str(generated), args.root_suffix, args.dry_run, Writer(stub_ext=args.stub_extension))
            placed = {str(root): root.name for root in generated.iterdir()}
            build_data.update(force_include=placed, force_include_editable=placed)
            self.generated = scope.pop_all()

    @override
    def finalize(self, version: str, build_data: dict[str, object], artifact_path: str) -> None:
        self.generated.close()
