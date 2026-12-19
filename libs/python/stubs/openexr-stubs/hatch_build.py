"""Generate stubs from the OpenEXR bindings installed for the build."""

from contextlib import ExitStack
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

# --- [PARSERS] --------------------------------------------------------------------------


class BoundAnnotations(ExtractSignaturesFromPybind11Docstrings):
    """Resolve C++ types against registered Python classes."""

    module: str

    @override
    def parse_type_str(self, annotation_str: str) -> ResolvedType | InvalidExpression | Value:
        parts = annotation_str.strip().split("::")
        match parts:
            case [_, *path] if path and all(part.isidentifier() for part in parts):
                try:
                    bound = resolve_name(f"{self.module}:{'.'.join(path)}")
                except AttributeError:
                    return self.parse_annotation_str("typing.Never")
                return ResolvedType(name=self.handle_type(bound)) if isinstance(bound, type) else self.parse_annotation_str("typing.Never")
            case _:
                return super().parse_type_str(annotation_str)


# --- [COMPOSITION] ----------------------------------------------------------------------


class StubsHook(BuildHookInterface[BuilderConfig]):
    """Include the generated stub package in standard and editable wheels."""

    @override
    def initialize(self, version: str, build_data: dict[str, object]) -> None:
        args = arg_parser().parse_args(("OpenEXR", "--root-suffix=-stubs"), namespace=CLIArgs())
        parser = type("BindingParser", (BoundAnnotations, type(stub_parser_from_args(args))), {"module": args.module_names[0]})
        printer = Printer(invalid_expr_as_ellipses=True)
        with ExitStack() as scope:
            generated = Path(scope.enter_context(TemporaryDirectory()))
            run(parser(), printer, args.module_names, str(generated), args.root_suffix, args.dry_run, Writer(stub_ext=args.stub_extension))
            placed = {str(root): root.name for root in generated.iterdir()}
            build_data.update(force_include=placed, force_include_editable=placed)
            self.generated = scope.pop_all()

    @override
    def finalize(self, version: str, build_data: dict[str, object], artifact_path: str) -> None:
        self.generated.close()
