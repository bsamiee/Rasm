"""Wheel build hook generating the PyOpenColorIO stubs with pybind11-stubgen from the OpenColorIO the build environment holds."""

from contextlib import ExitStack
from dataclasses import replace
import inspect
from itertools import accumulate, takewhile
import logging
from pathlib import Path
import re
from tempfile import TemporaryDirectory
import types
from typing import override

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

_MODULE = "PyOpenColorIO"
_SUFFIX = "-stubs"
_CXX_NAME = re.compile(r"\w+(?:::\w+)+")
_OBJECT_DEFAULT = re.compile(r"=\s*<")

# --- [OPERATIONS] -----------------------------------------------------------------------


def _opaque(enum: re.Pattern[str], args: str, /) -> str:
    """Replaces each default pybind11 printed as an object repr with `...`, keeping the enum member reprs pybind11-stubgen resolves."""
    match _OBJECT_DEFAULT.search(args):
        case None:
            return args
        case opened:
            start = opened.end() - 1
    depths = accumulate(1 if char == "<" else -1 if char == ">" else 0 for char in args[start:])
    end = next((index for index, depth in enumerate(depths, start + 1) if depth == 0), None)
    return args if end is None else f"{args[:start]}{args[start:end] if enum.fullmatch(args[start:end]) else '...'}{_opaque(enum, args[end:])}"


# --- [PARSERS] --------------------------------------------------------------------------


class _FixObjectReprDefaults(RewritePybind11EnumValueRepr, ExtractSignaturesFromPybind11Docstrings):
    """Prints `...` for each default pybind11 rendered as an object repr, the form no Python expression states, before the arguments split on its commas."""

    @override
    def parse_args_str(self, args_str: str) -> list[Argument]:
        return super().parse_args_str(_opaque(self._pybind11_enum_pattern, args_str))


class _FixModuleNames(ExtractSignaturesFromPybind11Docstrings, ParserDispatchMixin, BaseParser):
    """Resolves the C++ names pybind11 printed before their type registered, and qualifies each builtin a name of the module shadows."""

    _scopes: tuple[types.ModuleType, ...] = ()

    # --- [SCOPE]

    @override
    def handle_module(self, path: QualifiedName, module: types.ModuleType) -> Module | None:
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
        name = super().handle_type(type_)
        shadowed = type_.__module__ == "builtins" and len(name) == 1 and any(getattr(scope, name[0], type_) is not type_ for scope in self._scopes[-1:])
        match self.parse_annotation_str(f"builtins.{name}") if shadowed else None:
            case ResolvedType(name=qualified):
                return qualified
            case _:
                return name

    @override
    def parse_annotation_str(self, annotation_str: str) -> ResolvedType | InvalidExpression | Value:
        named = annotation_str.strip()
        registered = (
            tuple(
                member
                for scope in self._scopes[-1:]
                for member in vars(scope).values()
                if inspect.isclass(member) and member.__module__ == scope.__name__ and member.__name__.endswith(named.rpartition("::")[2])
            )
            if _CXX_NAME.fullmatch(named)
            else ()
        )
        match registered:
            case (found,):
                return ResolvedType(name=self.handle_type(found))
            case _:
                return super().parse_annotation_str(annotation_str)


class _Parser(
    _FixObjectReprDefaults,
    _FixModuleNames,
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
    """Default stubgen mixins with fixes for OpenColorIO's names and opaque defaults."""


# --- [PRINTER] --------------------------------------------------------------------------


class _Printer(Printer):
    @override
    def print_function(self, func: Function) -> list[str]:
        """Drops defaults before a required positional argument, preserving keyword-only defaults."""
        positional = takewhile(lambda arg: not (arg.kw_only or arg.variadic or arg.kw_variadic), func.args)
        required = max((index for index, arg in enumerate(positional) if arg.default is None), default=-1)
        args = [replace(arg, default=None) if index < required and arg.default is not None else arg for index, arg in enumerate(func.args)]
        return super().print_function(replace(func, args=args))


# --- [COMPOSITION] ----------------------------------------------------------------------


class StubsHook(BuildHookInterface[BuilderConfig]):
    """Generates the stubs into a folder the build holds, then places it as the wheel's `PyOpenColorIO-stubs` package, editable installs included."""

    @override
    def initialize(self, version: str, build_data: dict[str, object]) -> None:
        self.generated = TemporaryDirectory()
        parser = _Parser()  # type: ignore[no-untyped-call]
        parser.set_pybind11_enum_locations({re.compile(r".*"): f"{_MODULE}.{_MODULE}"})
        records = logging.StreamHandler()
        records.setFormatter(logging.Formatter("%(name)s - [%(levelname)7s] %(message)s"))
        logger.addHandler(records)
        try:
            run(parser, _Printer(invalid_expr_as_ellipses=True), [_MODULE], self.generated.name, root_suffix=_SUFFIX, dry_run=False, writer=Writer())
        finally:
            logger.removeHandler(records)
        root = Path(self.generated.name, f"{_MODULE}{_SUFFIX}")
        placed = {str(root): root.name}
        build_data.update(force_include=placed, force_include_editable=placed)

    @override
    def finalize(self, version: str, build_data: dict[str, object], artifact_path: str) -> None:
        self.generated.cleanup()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["StubsHook"]
