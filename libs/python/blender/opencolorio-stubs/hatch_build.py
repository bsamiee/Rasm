"""Wheel build hook generating the PyOpenColorIO stubs with pybind11-stubgen from the OpenColorIO the build environment holds."""

import ast
from contextlib import ExitStack
from dataclasses import replace
import inspect
from itertools import accumulate, takewhile
import logging
from pathlib import Path
import re
from tempfile import TemporaryDirectory
import types
from typing import Final, override

from hatchling.builders.config import BuilderConfig
from hatchling.builders.hooks.plugin.interface import BuildHookInterface
from pybind11_stubgen import run
from pybind11_stubgen.parser.mixins.error_handlers import LogErrors, logger, LoggerData, SuggestCxxSignatureFix
from pybind11_stubgen.parser.mixins.filter import (
    FilterClassMembers,
    FilterInvalidIdentifiers,
    FilterPybind11NativeEnumMembers,
    FilterPybind11ViewClasses,
    FilterPybindInternals,
    FilterTypingModuleAttributes,
)
from pybind11_stubgen.parser.mixins.fix import (
    FixBuiltinTypes,
    FixCurrentModulePrefixInTypeNames,
    FixMissing__all__Attribute,
    FixMissingEnumMembersAnnotation,
    FixMissingFieldDocString,
    FixMissingFixedSizeImport,
    FixMissingImports,
    FixMissingNoneHashFieldAnnotation,
    FixNumpyArrayFlags,
    FixNumpyDtype,
    FixPEP585CollectionNames,
    FixPybind11EnumStrDoc,
    FixRedundantBuiltinsAnnotation,
    FixRedundantMethodsFromBuiltinObject,
    FixScipyTypeArguments,
    FixTypingTypeNames,
    FixValueReprRandomAddress,
    OverridePrintSafeValues,
    RemoveSelfAnnotation,
    ReplaceReadWritePropertyWithField,
    RewritePybind11EnumValueRepr,
)
from pybind11_stubgen.parser.mixins.parse import BaseParser, ExtractSignaturesFromPybind11Docstrings, ParserDispatchMixin
from pybind11_stubgen.printer import Printer
from pybind11_stubgen.structs import Argument, Function, InvalidExpression, Module, QualifiedName, ResolvedType, Value
from pybind11_stubgen.writer import Writer

# --- [CONSTANTS] ------------------------------------------------------------------------

MODULE: Final = "PyOpenColorIO"
SUFFIX: Final = "-stubs"

# --- [OPERATIONS] -----------------------------------------------------------------------


def scrub_opaque_defaults(enum: re.Pattern[str], args: str, /) -> str:
    """Replaces top-level object-repr defaults (`= <...>`) outside string literals and brackets with `...`, keeping enum member reprs and unclosed `<`."""

    def advance(state: tuple[str | None, bool, int], ch: str) -> tuple[str | None, bool, int]:
        quote, escaped, depth = state
        if quote is not None:
            return (quote, False, depth) if escaped else (quote, True, depth) if ch == "\\" else (None, False, depth) if ch == quote else state
        if ch in {"'", '"'}:
            return (ch, False, depth)
        return (None, False, depth + 1) if ch in "([{" else (None, False, max(0, depth - 1)) if ch in ")]}" else state

    states = accumulate(args, advance, initial=(None, False, 0))
    equals = (
        index
        for index, (ch, (quote, _, depth)) in enumerate(zip(args, states, strict=False))
        if quote is None and depth == 0 and ch == "=" and args[index : index + 2] != "==" and (index == 0 or args[index - 1] not in {"!", "<", ">", "="})
    )
    start = next((len(args) - len(stripped) for eq in equals if (stripped := args[eq + 1 :].lstrip()) and stripped[0] == "<"), None)
    if start is None:
        return args
    depths = accumulate(1 if char == "<" else -1 if char == ">" else 0 for char in args[start:])
    end = next((index for index, depth in enumerate(depths, start + 1) if depth == 0), None)
    if end is None:
        return args
    token = args[start:end]
    return f"{args[:start]}{token if enum.fullmatch(token) else '...'}{scrub_opaque_defaults(enum, args[end:])}"


# --- [PARSERS] --------------------------------------------------------------------------


class FixObjectReprDefaults(RewritePybind11EnumValueRepr, ExtractSignaturesFromPybind11Docstrings):
    """Prints `...` for each top-level default pybind11 rendered as an object repr before argument splitting breaks on embedded commas or `=`."""

    @override
    def parse_args_str(self, args_str: str) -> list[Argument]:
        """Replaces opaque `<...>` object defaults outside string literals before delegating to pybind11-stubgen's argument parser."""
        return super().parse_args_str(scrub_opaque_defaults(self._pybind11_enum_pattern, args_str))


class FixModuleNames(ExtractSignaturesFromPybind11Docstrings, ParserDispatchMixin, BaseParser):
    """Resolves C++ namespace-qualified type names (`ns::Type`) printed before registration and qualifies builtins shadowed by module attributes."""

    _scopes: tuple[types.ModuleType, ...] = ()

    # --- [SCOPE]

    @override
    def handle_module(self, path: QualifiedName, module: types.ModuleType) -> Module | None:
        """Tracks the active module scope while parsing its members."""
        outer = self._scopes

        def restore() -> None:
            self._scopes = outer

        self._scopes = (*outer, module)
        with ExitStack() as scope:
            scope.callback(restore)
            return super().handle_module(path, module)

    # --- [NAMES]

    @override
    def handle_type(self, type_: type) -> QualifiedName:
        """Qualifies builtins as `builtins.<name>` whenever the current module defines an attribute with the same name."""
        name = super().handle_type(type_)
        shadowed = type_.__module__ == "builtins" and len(name) == 1 and any(getattr(scope, name[0], type_) is not type_ for scope in self._scopes[-1:])
        match self.parse_annotation_str(f"builtins.{name}") if shadowed else None:
            case ResolvedType(name=qualified):
                return qualified
            case _:
                return name

    @override
    def parse_annotation_str(self, annotation_str: str) -> ResolvedType | InvalidExpression | Value:
        """Resolves unambiguous C++ `ns::Class` annotations against classes registered on the current module."""
        named = annotation_str.strip()
        parts = named.split("::")
        registered = (
            tuple(member for scope in self._scopes[-1:] for member in vars(scope).values() if inspect.isclass(member) and member.__module__ == scope.__name__ and member.__name__.endswith(parts[-1]))
            if len(parts) > 1 and all(part.isidentifier() for part in parts)
            else ()
        )
        match registered:
            case (found,):
                return ResolvedType(name=self.handle_type(found))
            case _:
                return super().parse_annotation_str(annotation_str)


class StubParser(
    FixObjectReprDefaults,
    FixModuleNames,
    LoggerData,
    FixMissing__all__Attribute,
    FixMissingNoneHashFieldAnnotation,
    FixMissingImports,
    FilterTypingModuleAttributes,
    FixPEP585CollectionNames,
    FixTypingTypeNames,
    FixScipyTypeArguments,
    FixMissingFieldDocString,
    FixMissingFixedSizeImport,
    FixMissingEnumMembersAnnotation,
    OverridePrintSafeValues,
    FixNumpyDtype,
    FixNumpyArrayFlags,
    FixCurrentModulePrefixInTypeNames,
    FixBuiltinTypes,
    RewritePybind11EnumValueRepr,
    FilterClassMembers,
    ReplaceReadWritePropertyWithField,
    FilterInvalidIdentifiers,
    FixValueReprRandomAddress,
    FixRedundantBuiltinsAnnotation,
    FilterPybindInternals,
    FilterPybind11NativeEnumMembers,
    FilterPybind11ViewClasses,
    FixRedundantMethodsFromBuiltinObject,
    RemoveSelfAnnotation,
    FixPybind11EnumStrDoc,
    ExtractSignaturesFromPybind11Docstrings,
    ParserDispatchMixin,
    BaseParser,
    LogErrors,
    SuggestCxxSignatureFix,
):
    """Default stubgen mixins with structured fixes for OpenColorIO's C++ names and opaque defaults."""


# --- [PRINTER] --------------------------------------------------------------------------


class StubPrinter(Printer):
    """Stub printer dropping invalid defaults before required positional arguments while keeping keyword-only defaults."""

    @override
    def print_function(self, func: Function) -> list[str]:
        """Drops defaults before a required positional argument, preserving keyword-only defaults."""
        positional = takewhile(lambda arg: not (arg.kw_only or arg.variadic or arg.kw_variadic), func.args)
        required = max((index for index, arg in enumerate(positional) if arg.default is None), default=-1)
        args = [replace(arg, default=None) if index < required and arg.default is not None else arg for index, arg in enumerate(func.args)]
        return super().print_function(replace(func, args=args))


# --- [COMPOSITION] ----------------------------------------------------------------------


class StubsHook(BuildHookInterface[BuilderConfig]):
    """Generates and AST-verifies the `PyOpenColorIO-stubs` package in a temporary folder, including editable installs."""

    @override
    def initialize(self, version: str, build_data: dict[str, object]) -> None:
        """Runs pybind11-stubgen on installed `PyOpenColorIO`, parses every emitted `.pyi` with `ast.parse`, and registers wheel inclusion."""
        self.generated = TemporaryDirectory()
        parser = StubParser()  # type: ignore[no-untyped-call]
        parser.set_pybind11_enum_locations({re.compile(r".*"): f"{MODULE}.{MODULE}"})
        records = logging.StreamHandler()
        records.setFormatter(logging.Formatter("%(name)s - [%(levelname)7s] %(message)s"))
        logger.addHandler(records)
        try:
            run(parser, StubPrinter(invalid_expr_as_ellipses=True), [MODULE], self.generated.name, root_suffix=SUFFIX, dry_run=False, writer=Writer())
        finally:
            logger.removeHandler(records)
        root = Path(self.generated.name, f"{MODULE}{SUFFIX}")
        if not tuple(ast.parse(stub.read_text(encoding="utf-8"), filename=str(stub)) for stub in sorted(root.rglob("*.pyi"))):
            message = f"pybind11-stubgen emitted no .pyi files under {root}"
            raise RuntimeError(message)
        placed = {str(root): root.name}
        build_data.update(force_include=placed, force_include_editable=placed)

    @override
    def finalize(self, version: str, build_data: dict[str, object], artifact_path: str) -> None:
        """Removes the temporary directory holding generated stubs once the wheel build completes."""
        self.generated.cleanup()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["StubsHook"]
