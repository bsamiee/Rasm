"""Wheel build hook generating stubs from the installed OpenEXR bindings."""

from pathlib import Path
from pkgutil import resolve_name
from tempfile import TemporaryDirectory
from typing import override

from hatchling.builders.config import BuilderConfig
from hatchling.builders.hooks.plugin.interface import BuildHookInterface
from pybind11_stubgen import arg_parser, CLIArgs, run, stub_parser_from_args
from pybind11_stubgen.parser.mixins.parse import ExtractSignaturesFromPybind11Docstrings
from pybind11_stubgen.printer import Printer
from pybind11_stubgen.structs import InvalidExpression, ResolvedType, Value
from pybind11_stubgen.writer import Writer

# --- [MODELS] ---------------------------------------------------------------------------


class BoundAnnotations(ExtractSignaturesFromPybind11Docstrings):
    """C++ names resolve through Python bindings. Unbound argument types have no Python inhabitants."""

    module: str

    @override
    def parse_annotation_str(self, annotation_str: str) -> ResolvedType | InvalidExpression | Value:
        match annotation_str.strip().split("::"):
            case [_, *path, name]:
                try:
                    bound = resolve_name(f"{self.module}:{'.'.join((*path, name))}")
                except AttributeError:
                    return super().parse_annotation_str("typing.Never")
                return ResolvedType(name=self.handle_type(bound))
            case _:
                return super().parse_annotation_str(annotation_str)


# --- [COMPOSITION] ----------------------------------------------------------------------


class StubsHook(BuildHookInterface[BuilderConfig]):
    """Generates the stubs into a temporary folder, including them in wheel and editable installs."""

    @override
    def initialize(self, version: str, build_data: dict[str, object]) -> None:
        self.generated = TemporaryDirectory()
        args = arg_parser().parse_args(("OpenEXR", "--root-suffix=-stubs"), namespace=CLIArgs())
        parser = type("BindingParser", (BoundAnnotations, type(stub_parser_from_args(args))), {"module": args.module_names[0]})
        printer = Printer(invalid_expr_as_ellipses=not args.print_invalid_expressions_as_is, print_value_comments=args.print_value_comments)
        run(parser(), printer, args.module_names, self.generated.name, args.root_suffix, args.dry_run, Writer(stub_ext=args.stub_extension))
        placed = {str(root): root.name for root in Path(self.generated.name).iterdir()}
        build_data.update(force_include=placed, force_include_editable=placed)

    @override
    def finalize(self, version: str, build_data: dict[str, object], artifact_path: str) -> None:
        self.generated.cleanup()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["StubsHook"]
