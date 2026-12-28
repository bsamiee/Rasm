"""Signatures the build hook writes where a binding states them wrongly or in C++ terms."""

import ast
from collections.abc import Mapping
from contextlib import ExitStack
from itertools import groupby
from pathlib import Path

from hatchling.builders.hooks.custom import CustomBuildHook
from hatchling.builders.wheel import WheelBuilder
import PyOpenColorIO
import pytest

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def members(pytestconfig: pytest.Config, tmp_path_factory: pytest.TempPathFactory) -> Mapping[str, tuple[ast.FunctionDef, ...]]:
    """Overloads of each method in the stubs of a wheel, by `<package>:<class>.<method>`."""
    builder = WheelBuilder(str(pytestconfig.rootpath / "libs/python/graphics/imaging-stubs"))
    hook = CustomBuildHook(builder.root, {}, builder.config, builder.metadata, str(tmp_path_factory.mktemp("wheel")), builder.PLUGIN_NAME)
    build_data = builder.get_default_build_data()
    hook.initialize("standard", build_data)
    with ExitStack() as cleanup:
        cleanup.callback(hook.finalize, "standard", build_data, "")
        stubs = ((root.name.removesuffix("-stubs"), ast.parse(path.read_text(encoding="utf-8"))) for root in map(Path, build_data["force_include"]) for path in root.rglob("*.pyi"))
        methods = sorted(
            (
                (f"{package}:{owner.name}.{node.name}", node)
                for package, tree in stubs
                for owner in ast.walk(tree)
                if isinstance(owner, ast.ClassDef)
                for node in owner.body
                if isinstance(node, ast.FunctionDef)
            ),
            key=lambda row: row[0],
        )
    return {name: tuple(node for _, node in rows) for name, rows in groupby(methods, key=lambda row: row[0])}


# --- [OPERATIONS] -----------------------------------------------------------------------


def results(overloads: tuple[ast.FunctionDef, ...], /) -> set[str]:
    """Returns the result types the overloads of a method state."""
    return {ast.unparse(node.returns) for node in overloads if node.returns is not None}


# --- [TESTS] ----------------------------------------------------------------------------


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
    stated = {f"{type(owner).__name__}.{name}": results(members[f"PyOpenColorIO:{type(owner).__name__}.{name}"]) for owner, name, _ in lookups}
    assert {member: result for member, result in stated.items() if not all(kind.endswith(" | None") for kind in result)} == {}
    assert results(members["PyOpenColorIO:ColorSpaceIterator.__next__"]) == {"ColorSpace"}
    assert results(members["PyOpenColorIO:ColorSpaceMenuParameters.getConfig"]) == {"Config"}


def test_signatures_read_as_python(members: Mapping[str, tuple[ast.FunctionDef, ...]]) -> None:
    """A default printed with commas and brackets stays one value, None can be passed where it is the default and nowhere else, and a class pybind11 names in C++ reads by its Python name."""
    *_, curves = members["PyOpenColorIO:GradingRGBCurve.__init__"]
    assert ast.unparse(curves.args) == f"self, {', '.join(f'{name}: GradingBSplineCurve=...' for name in ('red', 'green', 'blue', 'master'))}"
    (named,) = members["PyOpenColorIO:NamedTransform.__init__"][-1:]
    assert {ast.unparse(argument.annotation) for argument in named.args.args if argument.annotation is not None and argument.arg.endswith("Transform")} == {"Transform | None"}
    assert {ast.unparse(node.args) for node in members["PyOpenColorIO:Config.getColorSpace"]} == {"self, name: str"}
    assert results(members["MaterialX:Element.getDocument"]) == {"Document"}
