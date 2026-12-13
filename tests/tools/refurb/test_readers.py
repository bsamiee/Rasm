"""RASM106: names one unit reads or none reads, private names read outside their module, and private-module exports no other file reads, counted across the cross-module reader graph of every file in the build."""

from contextlib import chdir
from dataclasses import replace
from pathlib import Path
from textwrap import dedent

import pytest
from refurb.error import Error, ErrorCode
from refurb.main import run_refurb
from refurb.settings import load_settings

from rasm.refurb.readers import ErrorNameReaders

# --- [CONSTANTS] ------------------------------------------------------------------------

RULES = (ErrorNameReaders,)
CASES = frozendict(
    nested_readers=dedent("""\
        def _within(value: float) -> float:  # expect: RASM106 `_within` `nested_readers.summed` "one reader"
            return value * 2.0

        def _beyond(value: float) -> float:  # expect: RASM106 `_beyond` `nested_readers.counted` "one reader"
            return value * 3.0

        def _shared(value: float) -> float:
            return value * 4.0

        def _layered(values: list[float]) -> float:  # expect: RASM106 `_layered` `nested_readers.layered` "one reader"
            total = 0.0
            for value in values:
                if value:
                    while total < value:
                        total += 1.0
            return total

        def _twice(value: float) -> float:
            return value + 1.0

        def _unread(value: float) -> float:  # expect: RASM106 `_unread` "no reader, delete"
            return value

        def summed(rows: list[list[float]], flag: bool) -> float:
            total = 0.0
            for row in rows:
                for value in row:
                    if flag:
                        total += _within(value)
            return total + _shared(total)

        def counted(rows: list[list[float]], flag: bool) -> float:
            total = 0.0
            for row in rows:
                for value in row:
                    if flag:
                        while total < 1:
                            total += _beyond(value)
            return total + _shared(total)

        def layered(values: list[float]) -> float:
            return _layered(values) + _twice(_twice(1.0))
    """),
    _shapes=dedent("""\
        def _hidden(value: float) -> float:
            return value

        def lonely(value: float) -> float:
            return value

        def wanted(value: float) -> float:
            return value

        def renamed(value: float) -> float:
            return value

        __all__ = ["lonely", "renamed", "wanted"]  # expect: RASM106 `lonely` "no reader outside its file"
    """),
    shapes_reader=dedent("""\
        from _shapes import _hidden, wanted  # expect: RASM106 `_hidden` `_shapes` "is read outside"

        def doubled(value: float) -> float:
            return _hidden(value) + wanted(value)

        def tripled(value: float) -> float:
            return _hidden(value) * 3 + wanted(value)
    """),
    aliased_reader=dedent("""\
        import _shapes as shapes
        from _shapes import renamed as alias

        def halved(value: float) -> float:
            return shapes._hidden(value) / 2 + alias(value)  # expect: RASM106 `_hidden` `_shapes` "is read outside"

        def quartered(value: float) -> float:
            return shapes.wanted(value) / 4 + alias(value)
    """),
    public_exports=dedent("""\
        def offered(value: float) -> float:
            return value

        __all__ = ["offered"]
    """),
    class_members=dedent("""\
        class _Helper:
            _ONE_ANNOT = int  # expect: RASM106 `_ONE_ANNOT` `class_members:5` "one reader"
            _SHARED_ANNOT = str

            count: _ONE_ANNOT
            first: _SHARED_ANNOT
            second: _SHARED_ANNOT

            def _only_once(self, value: int) -> int:  # expect: RASM106 `_only_once` `class_members._Helper.run` "one reader"
                return value + 1

            def _never_read(self, value: int) -> int:  # expect: RASM106 `_never_read` "no reader, delete"
                return value - 1

            def _shared_step(self, value: int) -> int:
                return value * 2

            def run(self, value: int) -> int:
                return self._only_once(value) + self._shared_step(value)

            def other(self, value: int) -> int:
                return self._shared_step(value)

        def entry(helper: _Helper) -> int:
            return helper.run(1) + helper.other(2)
    """),
    rebuilt_constants=dedent("""\
        _FOLDED = 42  # expect: RASM106 `_FOLDED` `rebuilt_constants.read` "one reader"
        _REBUILT = [1, 2, 3]
        _BUILT_BY_CALL = tuple(range(4))

        def read() -> int:
            return _FOLDED + len(_REBUILT) + len(_BUILT_BY_CALL)
    """),
)

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.parametrize("case", ["nested_readers", "_shapes", "shapes_reader", "aliased_reader", "public_exports", "class_members", "rebuilt_constants"])
def test_a_name_reports_by_the_readers_the_build_graph_gives_it(unmatched: frozendict[str, tuple[tuple[str, ...], tuple[str, ...]]], case: str) -> None:
    """A name reports by the readers the build graph gives it, each message naming its kind.

    A function one unit reads once reports with the unit to rebuild, whatever the nesting of its read or the depth of its body, and one read twice in its unit or one two units read passes.
    An unread private function reports for deletion.
    A private name another module imports or reads through a module alias reports there, a private module's export no other file reads reports at its `__all__`, and an export read under an import alias or a public module's export passes.
    """
    assert unmatched[case] == ((), ())


def test_pyproject_scripts_and_entry_points_exempt_their_targets(tmp_path: Path) -> None:
    """Functions named in `[project.scripts]` or `[project.entry-points]` are treated as public roots while unlisted private siblings still report."""
    (tmp_path / "pyproject.toml").write_text(
        dedent("""\
            [project]
            name = "sample"
            version = "0.1.0"

            [project.scripts]
            sample-cli = "entry:_cli_main"

            [project.entry-points."sample.plugins"]
            plug = "entry:_plugin_hook"
        """),
        encoding="utf-8",
    )
    entry_path = tmp_path / "entry.py"
    entry_path.write_text(
        dedent("""\
            def _cli_main() -> int:
                return 0

            def _plugin_hook() -> int:
                return 1

            def _orphan() -> int:
                return 2
        """),
        encoding="utf-8",
    )
    with chdir(tmp_path):
        settings = load_settings([])
        found = run_refurb(replace(settings, files=[str(tmp_path)], enable_all=False, disable_all=True, enable={ErrorCode.from_error(ErrorNameReaders)}))
    errors = [error for error in found if isinstance(error, Error)]
    assert [(error.line, error.msg) for error in errors] == [(7, "`_orphan` has no reader, delete it")]


def test_reader_index_uses_the_current_mypy_build(tmp_path: Path) -> None:
    """Adding a qualified reader between builds changes which declaration is still unused."""
    provider = tmp_path / "provider.py"
    consumer = tmp_path / "consumer.py"
    provider.write_text("def _supply() -> int:\n    return 7\n", encoding="utf-8")
    consumer.write_text("def received() -> int:\n    return 0\n", encoding="utf-8")
    with chdir(tmp_path):
        settings = replace(load_settings([]), files=[str(tmp_path)], enable_all=False, disable_all=True, enable={ErrorCode.from_error(ErrorNameReaders)})
        before = tuple(error.msg for error in run_refurb(settings) if isinstance(error, Error))
        consumer.write_text("import provider\n\ndef received() -> int:\n    return provider._supply()\n", encoding="utf-8")
        after = tuple(error.msg for error in run_refurb(settings) if isinstance(error, Error))

    assert before == ("`_supply` has no reader, delete it",)
    assert after == ("`_supply` is read outside `provider`, rebuild its reader around the capability the owning module exposes",)
