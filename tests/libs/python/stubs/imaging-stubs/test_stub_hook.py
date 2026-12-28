"""Native signature translation, lookups that can miss, element types, and the staging lifetime under Hatch."""

import ast
from collections.abc import Callable, Mapping
from contextlib import ExitStack
import importlib.util
from pathlib import Path
import re
from types import ModuleType

from hatchling.builders.hooks.custom import CustomBuildHook
from hatchling.builders.wheel import WheelBuilder
import numpy
import OpenEXR
from pybind11_stubgen import arg_parser, CLIArgs
from pybind11_stubgen.parser.mixins.error_handlers import LocalErrors, LoggerData
from pybind11_stubgen.structs import Function, Identifier, Import, InvalidExpression, QualifiedName
import PyOpenColorIO
import pytest

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def stub_project(pytestconfig: pytest.Config) -> Path:
    """Locate the member that declares the build hook."""
    return pytestconfig.rootpath / "libs/python/stubs/imaging-stubs"


@pytest.fixture(scope="module")
def hook_module(stub_project: Path) -> ModuleType:
    """Loads the build hook once for the test file."""
    spec = importlib.util.spec_from_file_location("imaging_stubs_hatch_build", stub_project / "hatch_build.py")
    assert spec is not None
    assert spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


@pytest.fixture
def hook(stub_project: Path, tmp_path: Path) -> CustomBuildHook:
    """The build hook as Hatch creates it for a wheel."""
    builder = WheelBuilder(str(stub_project))
    return CustomBuildHook(builder.root, {}, builder.config, builder.metadata, str(tmp_path), builder.PLUGIN_NAME)


@pytest.fixture(scope="module")
def annotations(hook_module: ModuleType, tmp_path_factory: pytest.TempPathFactory) -> Callable[[ModuleType], Mapping[str, str]]:
    """Reads the return annotation of each `Class.member` from the stub generated for a module."""
    folder = tmp_path_factory.mktemp("stubs")
    hook_module.color_stubs(folder, PyOpenColorIO)
    hook_module.exr_stubs(folder, OpenEXR)

    def returns(module: ModuleType, /) -> Mapping[str, str]:
        package, *inner = module.__name__.split(".")
        tree = ast.parse(folder.joinpath(f"{package}-stubs", *inner, "__init__.pyi").read_text(encoding="utf-8"))
        owners = (node for node in ast.walk(tree) if isinstance(node, ast.ClassDef))
        members = ((owner.name, member) for owner in owners for member in owner.body if isinstance(member, ast.FunctionDef) and member.returns is not None)
        return {f"{owner}.{member.name}": ast.unparse(member.returns) for owner, member in members if member.returns is not None and ast.unparse(member.returns) != "None"}

    return returns


@pytest.fixture
def parser(hook_module: ModuleType) -> LoggerData:
    """Compose a fresh native signature parser for each case."""
    args = arg_parser().parse_args(("PyOpenColorIO", "--enum-class-locations=.*:PyOpenColorIO.PyOpenColorIO"), namespace=CLIArgs())
    bound: LoggerData = hook_module.bound_parser(args)
    return bound


# --- [TESTS] ----------------------------------------------------------------------------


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
def test_opaque_replaces_object_repr_defaults_and_keeps_enums_or_unclosed(hook_module: ModuleType, raw: str, expected: str) -> None:
    """Object repr defaults (including nested brackets and commas) become `...` while enum reprs, string literals, and unclosed `<` stay intact."""
    enum_pattern = re.compile(r"<Mode\.\w+: \d+>")
    assert hook_module.scrub_opaque_defaults(enum_pattern, raw) == expected


def test_parser_rewrites_object_repr_defaults_containing_commas_before_argument_splitting(parser: LoggerData) -> None:
    """An object repr containing commas parses as one argument defaulted to `...` instead of splitting mid-repr."""
    args = parser.parse_args_str("cfg: int = <Config a, b at 0xdead>, count: int = 2")
    assert [(arg.name, str(arg.default)) for arg in args] == [("cfg", "..."), ("count", "2")]


def test_parser_keeps_unclosed_angle_bracket_as_invalid_expression(parser: LoggerData) -> None:
    """An unclosed `<` default is left untouched so pybind11-stubgen flags it as an `InvalidExpression`."""
    with LocalErrors(QualifiedName.from_str("probe"), set(), parser.stack):
        (arg,) = parser.parse_args_str("broken: int = <unclosed")
    assert isinstance(arg.default, InvalidExpression)


def test_fix_module_names_resolves_cxx_annotations_and_qualifies_shadowed_builtins(parser: LoggerData) -> None:
    """Through `handle_module`, C++ `ns::Class` annotations resolve to the module's class and builtins shadowed by module attributes qualify as `builtins.<name>`."""
    probe = ModuleType("probe_mod")

    class LocalTransform:
        pass

    def make_transform(kind: type, count: int) -> object:
        return (kind, count)

    make_transform.__annotations__["return"] = "OpenColorIO_v2_5::LocalTransform"

    LocalTransform.__module__ = probe.__name__
    LocalTransform.__qualname__ = LocalTransform.__name__
    make_transform.__module__ = probe.__name__
    vars(probe).update(LocalTransform=LocalTransform, make_transform=make_transform, type="shadowing builtin type")

    parsed = parser.handle_module(QualifiedName.from_str(probe.__name__), probe)
    assert parsed is not None
    (function,) = parsed.functions
    signature = (function.name, tuple((arg.name, str(arg.annotation)) for arg in function.args), str(function.returns))
    assert signature == (make_transform.__name__, (("kind", "builtins.type"), ("count", "int")), LocalTransform.__name__)
    assert Import(name=None, origin=QualifiedName.from_str(type.__module__)) in parsed.imports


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
def test_printer_repairs_positional_defaults(hook_module: ModuleType, parser: LoggerData, arguments: str, expected: str) -> None:
    """Required positional arguments remove preceding defaults while keyword-only arguments preserve them."""
    printer = hook_module.StubPrinter(invalid_expr_as_ellipses=True)
    function = Function(name=Identifier("probe"), args=parser.parse_args_str(arguments))
    (printed,) = ast.parse("\n".join(printer.print_function(function))).body
    assert isinstance(printed, ast.FunctionDef)
    assert ast.unparse(printed.args) == expected


def test_stubs_hook_stages_one_folder_for_both_wheel_forms_and_removes_it(hook: CustomBuildHook) -> None:
    """Standard and editable wheels take the same staged packages, which `finalize` removes."""
    build_data = hook.build_config.builder.get_default_build_data()
    hook.initialize("standard", build_data)
    with ExitStack() as cleanup:
        cleanup.callback(hook.finalize, "standard", build_data, "")
        placed = build_data["force_include"]
        roots = tuple(map(Path, placed.keys()))
        assert build_data["force_include_editable"] == placed
        assert roots
        assert all(root.is_dir() for root in roots)
    assert not any(root.exists() for root in roots)


def test_color_lookups_answer_none_where_the_native_ones_do(annotations: Callable[[ModuleType], Mapping[str, str]]) -> None:
    """Each lookup an empty config, look or color space answers with None is annotated as an option, and iteration is not."""
    config, color_space, look = PyOpenColorIO.Config.CreateRaw(), PyOpenColorIO.ColorSpace(), PyOpenColorIO.Look()
    direction = PyOpenColorIO.COLORSPACE_DIR_TO_REFERENCE
    lookups = (
        *((getattr(PyOpenColorIO.Config, name), config, ("absent",)) for name in ("getColorSpace", "getLook", "getNamedTransform", "getViewTransform")),
        (PyOpenColorIO.Config.getConfigIOProxy, config, ()),
        (PyOpenColorIO.ColorSpace.getTransform, color_space, (direction,)),
        (PyOpenColorIO.Look.getTransform, look, ()),
    )
    returned = annotations(PyOpenColorIO.PyOpenColorIO)
    assert [lookup(owner, *arguments) for lookup, owner, arguments in lookups] == [None] * len(lookups)
    assert all(returned[f"{type(owner).__name__}.{lookup.__name__}"].endswith(" | None") for lookup, owner, _ in lookups)
    assert returned["ColorSpaceIterator.__next__"] == "ColorSpace"


def test_exr_containers_name_their_elements(annotations: Callable[[ModuleType], Mapping[str, str]], tmp_path: Path) -> None:
    """A file opened by `with` keeps its type, and the parts and channels it holds are the classes the annotations name."""
    path = tmp_path / "plate.exr"
    OpenEXR.File({"type": OpenEXR.scanlineimage}, {"Z": numpy.zeros((2, 2), numpy.float32)}).write(str(path))
    with OpenEXR.File(str(path)) as file:
        (part,), (name, channel) = file.parts, next(iter(file.channels().items()))
        returned = annotations(OpenEXR)
        assert returned["File.__enter__"] == type(file).__name__
        assert returned["File.parts"] == f"list[{type(part).__name__}]"
        assert returned["File.channels"] == returned["Part.channels"] == f"dict[{type(name).__name__}, {type(channel).__name__}]"
