"""TRZ106: names one unit reads or none reads, private names read outside their module, and private-module exports no other file reads, counted across the cross-module reader graph of every file in the build."""

from collections.abc import Callable
from pathlib import Path
from textwrap import dedent

from refurb.error import Error

from refurb_taraz.readers import ErrorNameReaders

# --- [VALUES] ---------------------------------------------------------------------------

RULES = (ErrorNameReaders,)
CASES = frozendict(
    nested_readers=dedent("""\
        from collections.abc import Callable
        from typing import TypeGuard

        def _within(value: float) -> int:  # expect: TRZ106 `_within` `round` `nested_readers.summed` "one reader"
            return round(value)

        def _beyond(value: float) -> float:  # expect: TRZ106 `_beyond` `abs` `nested_readers.counted` "one reader"
            return abs(value)

        def _shared(value: float) -> float:
            return value * 4.0

        def _layered(values: list[float]) -> float:
            total = 0.0
            for value in values:
                if value:
                    while total < value:
                        total += 1.0
            return total

        def _twice(value: float) -> float:
            return value + 1.0

        def _unread(value: float) -> float:  # expect: TRZ106 `_unread` "no reader, delete"
            return value

        def _takes_text(value: object) -> TypeGuard[Callable[[str], str]]:
            return callable(value)

        def shown(value: object) -> str:
            return value("text") if _takes_text(value) else ""

        def _kind(value: float) -> str:
            match value:
                case 0.0:
                    return "zero"
                case _:
                    return "other"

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

        def kinds(values: list[float]) -> tuple[str, ...]:
            return tuple(_kind(value) for value in values)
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

        __all__ = ["lonely", "renamed", "wanted"]  # expect: TRZ106 `lonely` "no reader outside its file"
    """),
    shapes_reader=dedent("""\
        from _shapes import _hidden, wanted  # expect: TRZ106 `_hidden` `_shapes` "is read outside"

        def doubled(value: float) -> float:
            return _hidden(value) + wanted(value)

        def tripled(value: float) -> float:
            return _hidden(value) * 3 + wanted(value)
    """),
    aliased_reader=dedent("""\
        import _shapes as shapes
        from _shapes import renamed as alias

        def halved(value: float) -> float:
            return shapes._hidden(value) / 2 + alias(value)  # expect: TRZ106 `_hidden` `_shapes` "is read outside"

        def quartered(value: float) -> float:
            return shapes.wanted(value) / 4 + alias(value)
    """),
    public_exports=dedent("""\
        def offered(value: float) -> float:
            return value

        def _hook(code: int) -> int:
            return code - 1

        __all__: tuple[str, ...] = ("offered", "_hook")
    """),
    class_members=dedent("""\
        class _Helper:
            _ONE_ANNOT = int  # expect: TRZ106 `_ONE_ANNOT` `class_members:5` "one reader"
            _SHARED_ANNOT = str

            count: _ONE_ANNOT
            first: _SHARED_ANNOT
            second: _SHARED_ANNOT

            def _only_once(self, value: int) -> int:
                return value + 1

            def _never_read(self, value: int) -> int:  # expect: TRZ106 `_never_read` "no reader, delete"
                return value - 1

            def _shared_step(self, value: int) -> int:
                return value * 2

            def run(self, value: int) -> int:
                return self._only_once(value) + self._shared_step(value)

            def other(self, value: int) -> int:  # expect: TRZ106 `other` `self._shared_step` `class_members.entry` "one reader"
                return self._shared_step(value)

        def entry(helper: _Helper) -> int:
            return helper.run(1) + helper.other(2)
    """),
    private_classes=dedent("""\
        import ast
        import json
        from typing import Any, ClassVar, override, Protocol

        import msgspec

        class _Box(msgspec.Struct, frozen=True):
            plain: str

            @classmethod  # expect: TRZ106 `of` `cls` `private_classes.boxed` "one reader"
            def of(cls, *, plain: str) -> _Box:
                return cls(plain=plain)

        class Base:
            def step(self) -> int:
                return 0

        class _Step(Base):
            @override
            def step(self) -> int:
                return 1

        class _Visitor(ast.NodeVisitor):
            def visit_Name(self, node: ast.Name) -> None:
                print(node.id)

        class _Sink:
            def write(self, text: str) -> int:
                return len(text)

        class Handler(Protocol):
            def opened(self) -> None: ...

            def closed(self) -> None: ...

        def served(handler: Handler | object) -> None:
            print(handler)

        class _Partial:
            def opened(self) -> None:
                print(self)

        class _Emitter:
            factor: ClassVar[float] = 1.0

            def scaled(self, value: float) -> float:
                return value * self.factor

        class _Sphere(_Emitter):
            factor = 4.0

        class _Callbacks:
            def on_event(self, name: bytes) -> None:
                print(name)

        class _Transformer(Any):
            @override
            def leave_Import(self, node: object) -> object:
                return node

            def leave_Name(self, node: object) -> object:
                return node

        class _Reader:
            def measured(self, value: float) -> float:
                return value * 2.0

        READ = _Reader()
        __all__ = ["READ", "boxed"]

        def boxed(host: Any) -> tuple[object, ...]:
            _Visitor().visit(ast.parse("x"))
            host(_Callbacks())
            json.dump({}, _Sink())
            served(_Partial()), served(_Partial())
            return _Box.of(plain="x"), _Step().step(), _Transformer(), _Sphere().scaled(1.0)
    """),
    rebuilt_constants=dedent("""\
        _FOLDED = 42  # expect: TRZ106 `_FOLDED` `rebuilt_constants.read` "one reader"
        _REBUILT = [1, 2, 3]
        _BUILT_BY_CALL = tuple(range(4))

        def read() -> int:
            return _FOLDED + len(_REBUILT) + len(_BUILT_BY_CALL)
    """),
    unrelated_members=dedent("""\
        class Other:
            def _never_read(self, value: float) -> float:
                return value + 2

            def measured(self, value: float) -> float:
                return self._never_read(value) + self._never_read(0)
    """),
)
REPAIRS = frozendict(
    unread=(
        dedent("""\
            from math import tau

            _SIZE = 4
            _TURN = tau


            # Nothing calls this.
            def _orphan() -> float:
                return _TURN


            def grown(value: int) -> int:
                return value + _SIZE
        """),
        dedent("""\
            def grown(value: int) -> int:
                return value + 4
        """),
    ),
    shared=(
        dedent("""\
            from itertools import count


            _numbers = count()


            def unnumbered() -> int:
                return 0


            def number() -> int:
                return next(_numbers) + next(_numbers)
        """),
    )
    * 2,
)

# --- [TESTS] ----------------------------------------------------------------------------


def test_a_name_reports_by_the_readers_the_build_graph_gives_it(unmatched: tuple[tuple[str, ...], tuple[str, ...]]) -> None:
    """A name reports by the readers the build graph gives it, each message naming its kind.

    A function forwarding its parameters that one unit reads once reports with its callee and the unit to call it from, whatever the nesting of its read, and one read twice in its unit, one two units read, and a stage or per-element decision doing more than forward pass.
    A predicate narrowing to a type its callee leaves out passes.
    A public member of a private class reads as a private member.
    An override, a member a subclass redeclares, a member of a protocol a parameter names where a call passes its class, a member of a class passed to an untyped callee, and a member of a host subclass or of a class with an unresolved base pass.
    An unread private function reports for deletion.
    A private name another module imports or reads through a module alias reports there, a private module's export no other file reads reports at its `__all__`, and an export read under an import alias or a public module's export passes.
    """
    assert unmatched == ((), ())


def test_pyproject_scripts_and_entry_points_exempt_their_targets(tmp_path: Path, check_sources: Callable[[Path, tuple[Path, ...]], tuple[Error, ...]]) -> None:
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
    found = check_sources(tmp_path, (entry_path,))
    assert [(error.line, error.msg) for error in found] == [(7, "`_orphan` has no reader, delete it")]


def test_reader_index_uses_the_current_mypy_build(tmp_path: Path, check_sources: Callable[[Path, tuple[Path, ...]], tuple[Error, ...]]) -> None:
    """Adding a qualified reader between builds changes which declaration is still unused."""
    provider = tmp_path / "provider.py"
    consumer = tmp_path / "consumer.py"
    provider.write_text("def _supply() -> int:\n    return 7\n", encoding="utf-8")
    consumer.write_text("def received() -> int:\n    return 0\n", encoding="utf-8")
    before = check_sources(tmp_path, (provider, consumer))
    consumer.write_text("import provider\n\ndef received() -> int:\n    return provider._supply()\n", encoding="utf-8")
    after = check_sources(tmp_path, (provider, consumer))

    assert tuple((error.filename, error.msg) for error in before) == ((str(provider), "`_supply` has no reader, delete it"),)
    assert tuple((error.filename, error.msg) for error in after) == ((str(consumer), "`_supply` is read outside `provider`, rebuild its reader around the capability the owning module exposes"),)


def test_a_repair_leaves_the_stated_source(repaired: frozendict[str, str], repair: str) -> None:
    """An unread declaration and a folded constant go with the imports they alone read, and a value holding state stays."""
    assert repaired[repair] == REPAIRS[repair][1]
