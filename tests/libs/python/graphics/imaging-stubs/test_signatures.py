"""Native signature translation, lookups that can miss, and the staging lifetime under Hatch."""

import ast
from collections.abc import Callable, Mapping
from contextlib import ExitStack
import importlib.util
from itertools import groupby
from pathlib import Path
import re
import sys
from types import ModuleType

from hatchling.builders.hooks.custom import CustomBuildHook
from hatchling.builders.wheel import WheelBuilder
import PyOpenColorIO
import pytest

# --- [OPERATIONS] -----------------------------------------------------------------------


def _results(overloads: tuple[ast.FunctionDef, ...], /) -> set[str]:
    """Returns the result types the overloads of a method state."""
    return {ast.unparse(node.returns) for node in overloads if node.returns is not None}


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def stub_project(pytestconfig: pytest.Config) -> Path:
    """Locate the member that declares the build hook."""
    return pytestconfig.rootpath / "libs/python/graphics/imaging-stubs"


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
def stubbed(hook_module: ModuleType, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Callable[[ModuleType], ast.Module]:
    """Reads back the stub the hook writes for a module."""

    def stub(module: ModuleType, /) -> ast.Module:
        monkeypatch.setitem(sys.modules, module.__name__, module)
        hook_module.generate(tmp_path, module)
        return ast.parse((tmp_path / f"{module.__name__}-stubs" / "__init__.pyi").read_text(encoding="utf-8"))

    return stub


@pytest.fixture
def translated(stubbed: Callable[[ModuleType], ast.Module]) -> Callable[[str], str]:
    """Returns the parameters the stub states for a function whose signature stands in its docstring alone, as pybind11 leaves it."""

    def parameters(arguments: str, /) -> str:
        module = ModuleType("probe_mod")

        def probe(*args: object, **kwargs: object) -> None:
            raise NotImplementedError(args, kwargs)

        probe.__annotations__.clear()
        probe.__module__, probe.__doc__ = module.__name__, f"probe({arguments}) -> None"
        vars(module).update(probe=probe)
        (function,) = (node for node in stubbed(module).body if isinstance(node, ast.FunctionDef))
        return ast.unparse(function.args)

    return parameters


@pytest.fixture(scope="module")
def members(hook_module: ModuleType, tmp_path_factory: pytest.TempPathFactory) -> Mapping[str, tuple[ast.FunctionDef, ...]]:
    """Overloads of each method in the stub of OpenColorIO, by `<class>.<method>`."""
    folder = tmp_path_factory.mktemp("stubs")
    hook_module.color_stubs(folder, PyOpenColorIO)
    methods = sorted(
        (
            (f"{owner.name}.{node.name}", node)
            for path in folder.rglob("*.pyi")
            for owner in ast.walk(ast.parse(path.read_text(encoding="utf-8")))
            if isinstance(owner, ast.ClassDef)
            for node in owner.body
            if isinstance(node, ast.FunctionDef)
        ),
        key=lambda row: row[0],
    )
    return {name: tuple(node for _, node in rows) for name, rows in groupby(methods, key=lambda row: row[0])}


# --- [TESTS] ----------------------------------------------------------------------------

# --- [PARAMETERS]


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


def test_parser_rewrites_object_repr_defaults_containing_commas_before_argument_splitting(translated: Callable[[str], str]) -> None:
    """An object repr containing commas parses as one argument defaulted to `...` instead of splitting mid-repr."""
    assert translated("cfg: int = <Config a, b at 0xdead>, count: int = 2") == "cfg: int=..., count: int=2"


def test_parser_keeps_unclosed_angle_bracket_as_invalid_expression(translated: Callable[[str], str], caplog: pytest.LogCaptureFixture) -> None:
    """An unclosed `<` default is left untouched so pybind11-stubgen reports it as an invalid expression."""
    translated("broken: int = <unclosed")
    assert "Invalid expression '<unclosed'" in caplog.text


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
def test_printer_repairs_positional_defaults(translated: Callable[[str], str], arguments: str, expected: str) -> None:
    """Required positional arguments remove preceding defaults while keyword-only arguments preserve them."""
    assert translated(arguments) == expected


def test_none_is_accepted_where_it_is_the_default_and_nowhere_else(translated: Callable[[str], str]) -> None:
    """An argument defaulting to None takes None, and a required one stated so would hide a wrong call."""
    assert translated("a: str, b: str = None") == "a: str, b: str | None=None"


# --- [TYPES]


def test_fix_module_names_resolves_cxx_annotations_and_qualifies_shadowed_builtins(stubbed: Callable[[ModuleType], ast.Module]) -> None:
    """C++ `ns::Class` annotations resolve to the module's class and builtins shadowed by module attributes qualify as `builtins.<name>`."""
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

    body = stubbed(probe).body
    (function,) = (node for node in body if isinstance(node, ast.FunctionDef))
    assert (function.name, ast.unparse(function.args), _results((function,))) == (make_transform.__name__, "kind: builtins.type, count: int", {LocalTransform.__name__})
    assert "import builtins" in map(ast.unparse, body)


def test_color_lookups_answer_none_where_the_native_ones_do(members: Mapping[str, tuple[ast.FunctionDef, ...]]) -> None:
    """Each lookup an empty object answers with None says so, and the ones that always hold a value do not."""
    config, merger = PyOpenColorIO.Config.CreateRaw(), PyOpenColorIO.ConfigMerger.Create()
    lookups = (
        *((config, name, ("absent",)) for name in ("getColorSpace", "getLook", "getNamedTransform", "getViewTransform")),
        (config, "getConfigIOProxy", ()),
        (PyOpenColorIO.ColorSpace(), "getTransform", (PyOpenColorIO.COLORSPACE_DIR_TO_REFERENCE,)),
        (PyOpenColorIO.Look(), "getTransform", ()),
        (PyOpenColorIO.Baker(), "getConfig", ()),
        (merger, "getMergedConfig", ()),
        (merger, "getParams", (0,)),
    )
    assert [getattr(owner, name)(*arguments) for owner, name, arguments in lookups] == [None] * len(lookups)
    stated = {f"{type(owner).__name__}.{name}": _results(members[f"{type(owner).__name__}.{name}"]) for owner, name, _ in lookups}
    assert {member: result for member, result in stated.items() if not all(kind.endswith(" | None") for kind in result)} == {}
    assert _results(members["ColorSpaceIterator.__next__"]) == {"ColorSpace"}
    assert _results(members["ColorSpaceMenuParameters.getConfig"]) == {"Config"}


# --- [STAGING]


def test_stubs_hook_stages_standard_and_editable_wheels(stub_project: Path, tmp_path: Path) -> None:
    """Share one staging directory across wheel modes and remove it on `finalize`."""
    builder = WheelBuilder(str(stub_project))
    hook = CustomBuildHook(builder.root, {}, builder.config, builder.metadata, str(tmp_path), builder.PLUGIN_NAME)
    build_data = builder.get_default_build_data()
    hook.initialize("standard", build_data)
    with ExitStack() as cleanup:
        cleanup.callback(hook.finalize, "standard", build_data, "")
        placed = build_data["force_include"]
        roots = tuple(map(Path, placed.keys()))
        assert build_data["force_include_editable"] == placed
        assert roots
        assert all(root.is_dir() for root in roots)
    assert not any(root.exists() for root in roots)
