"""PyOpenColorIO stub build hook (`hatch_build.py`): opaque default scrubbing, C++ name and builtin shadowing fixes, parameter ordering, and generated `.pyi` validity."""

import ast
from contextlib import ExitStack
import importlib.util
from pathlib import Path
import re
import types

from pybind11_stubgen.parser.mixins.error_handlers import LocalErrors, LoggerData
from pybind11_stubgen.parser.mixins.fix import RewritePybind11EnumValueRepr
from pybind11_stubgen.printer import Printer
from pybind11_stubgen.structs import Function, Identifier, InvalidExpression, QualifiedName
import pytest

# --- [CONSTANTS] ------------------------------------------------------------------------

_HOOK_PATH = Path(__file__).resolve().parents[5] / "libs/python/blender/opencolorio-stubs/hatch_build.py"

# --- [OPERATIONS] -----------------------------------------------------------------------


def _parser(hook_module: types.ModuleType, /) -> RewritePybind11EnumValueRepr:
    parser = vars(hook_module)["StubParser"]()
    assert isinstance(parser, RewritePybind11EnumValueRepr)
    parser.set_pybind11_enum_locations({re.compile(r".*"): "PyOpenColorIO.PyOpenColorIO"})
    return parser


@pytest.mark.parametrize(
    "raw, expected",
    [
        ("x: int = 1, y: str = 'a'", "x: int = 1, y: str = 'a'"),
        ("text: str = 'a = <tag>', cfg: Config = <Obj at 0x1>", "text: str = 'a = <tag>', cfg: Config = ..."),
        ("cfg: Config = <PyOpenColorIO.Config at 0x104a>", "cfg: Config = ..."),
        ("nested: Box = <Outer <Inner at 0x1> at 0x2>, n: int = 3", "nested: Box = ..., n: int = 3"),
        ("mode: Mode = <Mode.LINEAR: 0>, cfg: Config = <Obj at 0x1>", "mode: Mode = <Mode.LINEAR: 0>, cfg: Config = ..."),
        ("broken: Box = <unclosed", "broken: Box = <unclosed"),
        ("a: A = <A, 1>, b: B = <B, 2>", "a: A = ..., b: B = ..."),
    ],
)
def test_opaque_replaces_object_repr_defaults_and_keeps_enums_or_unclosed(hook_module: types.ModuleType, raw: str, expected: str) -> None:
    """Object repr defaults (including nested brackets and commas) become `...` while enum reprs, string literals, and unclosed `<` stay intact."""
    enum_pattern = re.compile(r"<Mode\.\w+: \d+>")
    scrub = vars(hook_module)["scrub_opaque_defaults"]
    assert scrub(enum_pattern, raw) == expected


def test_parser_rewrites_object_repr_defaults_containing_commas_before_argument_splitting(hook_module: types.ModuleType) -> None:
    """An object repr containing commas parses as one argument defaulted to `...` instead of splitting mid-repr."""
    parser = _parser(hook_module)
    args = parser.parse_args_str("cfg: int = <Config a, b at 0xdead>, count: int = 2")
    assert [(arg.name, str(arg.default)) for arg in args] == [("cfg", "..."), ("count", "2")]


def test_parser_keeps_unclosed_angle_bracket_as_invalid_expression(hook_module: types.ModuleType) -> None:
    """An unclosed `<` default is left untouched so pybind11-stubgen flags it as an `InvalidExpression`."""
    parser = _parser(hook_module)
    assert isinstance(parser, LoggerData)
    with LocalErrors(QualifiedName.from_str("probe"), set(), parser.stack):
        (arg,) = parser.parse_args_str("broken: int = <unclosed")
    assert isinstance(arg.default, InvalidExpression)


def test_fix_module_names_resolves_cxx_annotations_and_qualifies_shadowed_builtins(hook_module: types.ModuleType) -> None:
    """Through `handle_module`, C++ `ns::Class` annotations resolve to the module's class and builtins shadowed by module attributes qualify as `builtins.<name>`."""
    probe = types.ModuleType("probe_mod")

    class LocalTransform:
        pass

    def make_transform(kind: object, count: int) -> object:
        return (kind, count)

    make_transform.__annotations__ = {"kind": type, "count": int, "return": "OpenColorIO_v2_5::LocalTransform"}

    LocalTransform.__module__ = probe.__name__
    LocalTransform.__qualname__ = "LocalTransform"
    make_transform.__module__ = probe.__name__
    vars(probe).update(LocalTransform=LocalTransform, make_transform=make_transform, type="shadowing builtin type")

    parser = _parser(hook_module)
    parsed = parser.handle_module(QualifiedName.from_str(probe.__name__), probe)
    assert parsed is not None
    rendered = "\n".join(Printer(invalid_expr_as_ellipses=True, print_value_comments=False).print_module(parsed))
    assert "def make_transform(kind: builtins.type, count: int) -> LocalTransform:" in rendered
    assert "import builtins" in rendered


@pytest.mark.parametrize(
    "arguments, expected",
    [
        ("a: int = 1, b: str", "a: int, b: str"),
        ("m: dict[str, int] = ..., n: list[tuple[int, str]] = [], req: float", "m: dict[str, int], n: list[tuple[int, str]], req: float"),
        ("self, x: int = 0, y: int", "self, x: int, y: int"),
        ("a: int, /, b: int = 1, *, c: int = 2, d: int", "a: int, /, b: int=1, *, c: int=2, d: int"),
        ("a: int = 1, *values: int, b: int", "a: int=1, *values: int, b: int"),
    ],
)
def test_printer_repairs_positional_defaults(hook_module: types.ModuleType, arguments: str, expected: str) -> None:
    """Required positional arguments remove preceding defaults while keyword-only arguments preserve them."""
    printer = vars(hook_module)["StubPrinter"](invalid_expr_as_ellipses=True)
    function = Function(name=Identifier("probe"), args=_parser(hook_module).parse_args_str(arguments))
    (printed,) = ast.parse("\n".join(printer.print_function(function))).body
    assert isinstance(printed, ast.FunctionDef)
    assert ast.unparse(printed.args) == expected


def test_stubs_hook_generates_valid_syntax_pyopencolorio_stubs(hook_module: types.ModuleType) -> None:
    """Running `StubsHook` against installed `PyOpenColorIO` emits syntactically valid `.pyi` stubs with zero future-annotations imports and cleans up on `finalize`."""
    hook = hook_module.StubsHook(".", {}, {}, None, "", "")
    build_data: dict[str, object] = {}
    hook.initialize("standard", build_data)
    with ExitStack() as cleanup:
        cleanup.callback(hook.finalize, "standard", build_data, "")
        placed = build_data["force_include"]
        assert isinstance(placed, dict)
        ((generated, name),) = placed.items()
        assert isinstance(generated, str)
        assert name == "PyOpenColorIO-stubs"
        assert build_data["force_include_editable"] == placed
        root = Path(generated)
        stubs = sorted(root.rglob("*.pyi"))
        assert stubs
        sources = tuple((stub, stub.read_text(encoding="utf-8")) for stub in stubs)
        assert all("from __future__ import annotations" not in text for _, text in sources)
        names = {node.name for stub, text in sources for node in ast.parse(text, filename=str(stub)).body if isinstance(node, ast.ClassDef)}
        assert {"Config", "ColorSpace", "ConfigMergingParameters", "GradingToneTransform", "Lut3DTransform"} <= names
    assert not root.exists()


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="module")
def hook_module() -> types.ModuleType:
    """Loads the build hook once for the test file."""
    spec = importlib.util.spec_from_file_location("opencolorio_stubs_hatch_build", _HOOK_PATH)
    assert spec is not None
    assert spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module
