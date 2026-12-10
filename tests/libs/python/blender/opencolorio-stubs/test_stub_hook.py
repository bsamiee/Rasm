"""PyOpenColorIO stub build hook (`hatch_build.py`): opaque default scrubbing, C++ name and builtin shadowing fixes, parameter ordering, and generated `.pyi` validity."""

import ast
import importlib.util
from pathlib import Path
import re
import types

from pybind11_stubgen.printer import Printer
from pybind11_stubgen.structs import Argument, InvalidExpression
import pytest

# --- [CONSTANTS] ------------------------------------------------------------------------

_HOOK_PATH = Path(__file__).resolve().parents[5] / "libs/python/blender/opencolorio-stubs/hatch_build.py"

# --- [OPERATIONS] -----------------------------------------------------------------------


def _load_hook() -> types.ModuleType:
    spec = importlib.util.spec_from_file_location("opencolorio_stubs_hatch_build", _HOOK_PATH)
    assert spec is not None
    assert spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _parser(hook_module: types.ModuleType, /) -> object:
    parser = vars(hook_module)["_Parser"]()
    parser.set_pybind11_enum_locations({re.compile(r".*"): "PyOpenColorIO.PyOpenColorIO"})
    return parser


@pytest.mark.parametrize(
    "raw, expected",
    [
        ("x: int = 1, y: str = 'a'", "x: int = 1, y: str = 'a'"),
        ("cfg: Config = <PyOpenColorIO.Config at 0x104a>", "cfg: Config = ..."),
        ("nested: Box = <Outer <Inner at 0x1> at 0x2>, n: int = 3", "nested: Box = ..., n: int = 3"),
        ("mode: Mode = <Mode.LINEAR: 0>, cfg: Config = <Obj at 0x1>", "mode: Mode = <Mode.LINEAR: 0>, cfg: Config = ..."),
        ("broken: Box = <unclosed", "broken: Box = <unclosed"),
        ("a: A = <A, 1>, b: B = <B, 2>", "a: A = ..., b: B = ..."),
    ],
)
def test_opaque_replaces_object_repr_defaults_and_keeps_enums_or_unclosed(hook_module: types.ModuleType, raw: str, expected: str) -> None:
    """Object repr defaults (including nested brackets and commas) become `...` while enum reprs and unclosed `<` stay intact."""
    enum_pattern = re.compile(r"<Mode\.\w+: \d+>")
    opaque = vars(hook_module)["_opaque"]
    assert opaque(enum_pattern, raw) == expected


def test_parser_rewrites_object_repr_defaults_containing_commas_before_argument_splitting(hook_module: types.ModuleType) -> None:
    """An object repr containing commas parses as one argument defaulted to `...` instead of splitting mid-repr."""
    parser = _parser(hook_module)
    args: list[Argument] = parser.parse_args_str("cfg: int = <Config a, b at 0xdead>, count: int = 2")  # type: ignore[attr-defined]
    assert [arg.name for arg in args] == ["cfg", "count"]
    assert str(args[0].default) == "..."
    assert str(args[1].default) == "2"


def test_parser_keeps_unclosed_angle_bracket_as_invalid_expression(hook_module: types.ModuleType) -> None:
    """An unclosed `<` default is left untouched so pybind11-stubgen flags it as an `InvalidExpression`."""
    parser = _parser(hook_module)
    parser.stack.append(types.SimpleNamespace(path="probe", errors=set()))  # type: ignore[attr-defined]
    (arg,) = parser.parse_args_str("broken: int = <unclosed")  # type: ignore[attr-defined]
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
    probe.LocalTransform = LocalTransform  # type: ignore[attr-defined]
    probe.make_transform = make_transform  # type: ignore[attr-defined]
    probe.type = "shadowing builtin type"  # type: ignore[attr-defined]

    parser = _parser(hook_module)
    parsed = parser.handle_module(vars(hook_module)["QualifiedName"].from_str("probe_mod"), probe)  # type: ignore[attr-defined]
    assert parsed is not None
    rendered = "\n".join(Printer(invalid_expr_as_ellipses=True, print_value_comments=False).print_module(parsed))
    assert "def make_transform(kind: builtins.type, count: int) -> LocalTransform:" in rendered
    assert "import builtins" in rendered


@pytest.mark.parametrize(
    "source, expected",
    [
        (
            "from __future__ import annotations\ndef f(a: int = 1, b: str) -> None: ...\n",
            "def f(a: int, b: str) -> None: ...\n",
        ),
        (
            "def g(m: dict[str, int] = ..., n: list[tuple[int, str]] = [], req: float) -> int: ...\n",
            "def g(m: dict[str, int], n: list[tuple[int, str]], req: float) -> int: ...\n",
        ),
        (
            "def h(a: int, /, b: int = 1, *, c: int = 2) -> None: ...\n",
            "def h(a: int, /, b: int = 1, *, c: int = 2) -> None: ...\n",
        ),
        (
            "class Box:\n    def method(self, x: int = 0, y: int) -> None: ...\n",
            "class Box:\n    def method(self, x: int, y: int) -> None: ...\n",
        ),
        (
            "VALUE: int = 1\n",
            "VALUE: int = 1\n",
        ),
    ],
)
def test_stubs_hook_reorders_defaults_and_strips_future_annotations(hook_module: types.ModuleType, monkeypatch: pytest.MonkeyPatch, source: str, expected: str) -> None:
    """`StubsHook.initialize` drops `from __future__ import annotations` and strips defaults before required parameters while respecting nested brackets."""

    def fake_run(_parser: object, _printer: object, _modules: object, out_dir: str, **_kwargs: object) -> None:
        stub_dir = Path(out_dir, "PyOpenColorIO-stubs")
        stub_dir.mkdir(parents=True, exist_ok=True)
        (stub_dir / "__init__.pyi").write_text(source, encoding="utf-8")

    monkeypatch.setattr(hook_module, "run", fake_run)
    hook = hook_module.StubsHook(".", {}, {}, None, "", "")
    build_data: dict[str, object] = {}
    hook.initialize("standard", build_data)
    try:
        placed = build_data["force_include"]
        assert isinstance(placed, dict)
        root = Path(next(iter(placed)))
        written = (root / "__init__.pyi").read_text(encoding="utf-8")
        assert written == expected
        ast.parse(written)
    finally:
        hook.finalize("standard", build_data, "")
    assert not root.exists()


def test_stubs_hook_generates_valid_syntax_pyopencolorio_stubs(hook_module: types.ModuleType) -> None:
    """Running `StubsHook` against installed `PyOpenColorIO` emits syntactically valid `.pyi` stubs with zero future-annotations imports and cleans up on `finalize`."""
    hook = hook_module.StubsHook(".", {}, {}, None, "", "")
    build_data: dict[str, object] = {}
    hook.initialize("standard", build_data)
    try:
        placed = build_data["force_include"]
        assert isinstance(placed, dict)
        assert build_data["force_include_editable"] == placed
        root = Path(next(iter(placed)))
        assert placed[str(root)] == "PyOpenColorIO-stubs"
        stubs = sorted(root.rglob("*.pyi"))
        assert stubs
        names: set[str] = set()
        for stub in stubs:
            text = stub.read_text(encoding="utf-8")
            assert "from __future__ import annotations" not in text
            tree = ast.parse(text, filename=str(stub))
            names.update(node.name for node in tree.body if isinstance(node, ast.ClassDef))
        assert {"Config", "ColorSpace", "GradingToneTransform", "Lut3DTransform"} <= names
    finally:
        hook.finalize("standard", build_data, "")
    assert not root.exists()


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="module")
def hook_module() -> types.ModuleType:
    """Loads `libs/python/blender/opencolorio-stubs/hatch_build.py` as a module once for the test file."""
    return _load_hook()
