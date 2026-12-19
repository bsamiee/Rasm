"""Pytest plugin loaded inside Blender: extension fixtures, scene isolation, and host test hooks."""

from collections import Counter
from collections.abc import Callable, Generator, Iterator, Mapping
from contextlib import AbstractContextManager, ExitStack
from importlib import import_module
import inspect
from pathlib import Path
import re
import sys
from tempfile import mkdtemp
from types import MappingProxyType, ModuleType
from typing import Protocol, TYPE_CHECKING

import bpy
from expression import Option
from expression.collections import seq
import msgspec
import pytest

from rasm.blender.commands.native import called, Setting
from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.lifecycle.registration import Declarations, Registration
from rasm.blender_host.archive import read_manifest
from rasm.blender_host.bench.cycles_log import CyclesMetrics, parse_cycles_log
from rasm.blender_host.bootstrap import collect_ui_cases
from rasm.blender_host.events import UiPump
from rasm.blender_host.runner import GpuBackend, RunMode
from rasm.blender_host.telemetry import datablock_counts, datablock_leaks, record_pre_teardown_peak, reset_peak
from rasm.records.faults import Outcome
from rasm.testing.outcomes import settled

if TYPE_CHECKING:
    import numpy
    from numpy.typing import NDArray

    from rasm.blender.render.compositor.effects import CompositorRecord, Mix
    from rasm.blender_host.sampling import PreviewSampler

# --- [TYPES] ----------------------------------------------------------------------------

type Registered = Callable[[Declarations], Identity]


class CallOp(Protocol):
    """Typed callable invoking a registered extension operator by identity, key, and parameters."""

    def __call__(self, active: Identity, key: str, params: Mapping[str, Setting | set[str] | Option[Setting]] = ..., /) -> Outcome[frozenset[str]]:
        """Calls operator `key` registered under `active` with `params`."""
        ...


# --- [CONSTANTS] ------------------------------------------------------------------------

_SAFE_NODE = re.compile(r"[^A-Za-z0-9_.-]+")
_RENDERS = pytest.StashKey[dict[str, tuple[CyclesMetrics, ...]]]()

# --- [OPERATIONS] -----------------------------------------------------------------------


def _handler_lists() -> Mapping[str, list[object]]:
    return {name: value for name in dir(bpy.app.handlers) if not name.startswith("_") and isinstance(value := getattr(bpy.app.handlers, name), list)}


def _handler_changes(name: str, before: tuple[int, ...], after: tuple[int, ...], /) -> str:
    original, current = Counter(before), Counter(after)
    added, removed = (sum(delta.values()) for delta in (current - original, original - current))
    return f"handlers.{name}: +{added} leaked, -{removed} removed" if added or removed else f"handlers.{name}: reordered"


def _reset_scene() -> None:
    match bpy.ops.wm.read_homefile(use_empty=True, use_factory_startup=True), bpy.context.scene:
        case status, bpy.types.Scene() as scene if status == {"FINISHED"}:
            scene.frame_set(1)
        case status, _:
            pytest.fail(f"Could not load an empty Blender scene ({status!r})", pytrace=False)


# --- [COMPOSITION] ----------------------------------------------------------------------


def pytest_addoption(parser: pytest.Parser, pluginmanager: pytest.PytestPluginManager) -> None:
    """Registers Blender host test options on the pytest CLI parser."""
    match pluginmanager.is_blocked("timeout"):
        case True:
            parser.addini("timeout", "Test-only deadline, inactive in benchmark mode", type="string")
        case False:
            pass
    group = parser.getgroup("blender", "In-Blender host testing options")
    group.addoption("--blender-archive", action="store", default=None, help="Path to the packed Blender extension .zip archive installed for this session.")
    group.addoption("--blender-extension", action="store", default=None, help="Fully-qualified enabled extension module name (bl_ext.user_default.<id>).")
    group.addoption("--blender-artifacts", action="store", default=None, help="Directory for test artifacts and failure evidence dumps.")
    group.addoption("--blender-mode", action="store", type=RunMode, default=RunMode.HEADLESS, choices=tuple(RunMode), help="Host execution mode active inside Blender.")
    group.addoption("--blender-gpu-backend", action="store", type=GpuBackend, default=None, choices=tuple(GpuBackend), help="GPU backend passed to Blender.")


def pytest_configure(config: pytest.Config) -> None:
    """Registers host-specific markers and verifies benchmark measurement isolation."""
    config.addinivalue_line("markers", "blender_ui: tests requiring a Blender UI window (--enable-event-simulate --no-window-focus)")
    config.addinivalue_line("markers", "blender_subprocess: tests launching an isolated Blender subprocess boundary")
    config.addinivalue_line("markers", "blender_gpu: benchmarks requiring an explicit hardware graphics backend")
    match config.getoption("--blender-artifacts"):
        case str(folder) if folder:
            Path(folder).mkdir(parents=True, exist_ok=True)
        case _:
            pass
    match config.getoption("--blender-mode"):
        case RunMode(measured=True) if active := tuple(name for name in ("randomly", "timeout") if config.pluginmanager.has_plugin(name)):
            raise pytest.UsageError(f"Blender benchmarks must disable measurement-distorting plugins: {active!r}")
        case _:
            pass


@pytest.hookimpl(tryfirst=True)
def pytest_pycollect_makeitem(collector: pytest.Module | pytest.Class, name: str, obj: object) -> list[pytest.Function] | None:
    """Collects marked generator tests for the timer-driven host rather than pytest's synchronous call protocol."""
    function = obj.__func__ if isinstance(obj, staticmethod | classmethod) else obj
    if not (inspect.isgeneratorfunction(function) and collector.istestfunction(obj, name) and getattr(function, "__test__", True)):
        return None
    item = pytest.Function.from_parent(collector, name=name)
    return collect_ui_cases(collector, name, function) if item.get_closest_marker("blender_ui") is not None else None


def pytest_collection_modifyitems(config: pytest.Config, items: list[pytest.Item]) -> None:
    """Selects the cases of the mode's window kind, which `-m` narrows and never widens, and excludes GPU-only cases without a hardware backend."""
    windowed = config.getoption("--blender-mode").windowed
    gpu = config.getoption("--blender-gpu-backend") is not None
    kept = {item: (item.get_closest_marker("blender_ui") is not None) == windowed and (gpu or item.get_closest_marker("blender_gpu") is None) for item in items}
    config.hook.pytest_deselected(items=[item for item, keep in kept.items() if not keep])
    items[:] = [item for item, keep in kept.items() if keep]


def pytest_sessionstart(session: pytest.Session) -> None:
    """Resets the session-scoped pre-teardown peak accumulator and the render rows of each node."""
    reset_peak()
    session.config.stash[_RENDERS] = {}


@pytest.hookimpl(wrapper=True)
def pytest_runtest_makereport(item: pytest.Item) -> Generator[None, pytest.TestReport, pytest.TestReport]:
    """Keeps the Cycles renders a case's captured output reports, its measured rounds alone when pytest-benchmark ran it."""
    report = yield
    if report.when != "call":
        return report
    renders = tuple(row for stream in ("stderr", "stdout") for row in parse_cycles_log("".join(content for name, content in report.sections if name == f"Captured {stream} call")))
    if renders:
        benchmark = item.funcargs.get("benchmark") if isinstance(item, pytest.Function) else None
        match benchmark:
            case object(stats=object(iterations=int(iterations), stats=object(data=[_, *_] as rounds))) if iterations > 0:
                item.config.stash[_RENDERS][item.nodeid] = renders[-len(rounds) * iterations :]
            case _:
                item.config.stash[_RENDERS][item.nodeid] = renders
    return report


def pytest_sessionfinish(session: pytest.Session) -> None:
    """Writes each node's render rows to `metrics.json` under `--blender-artifacts`."""
    match session.config.getoption("--blender-artifacts"):
        case str(folder) if folder:
            Path(folder, "metrics.json").write_bytes(msgspec.json.format(msgspec.json.encode({"render": session.config.stash.get(_RENDERS, {})}), indent=2) + b"\n")
        case _:
            pass


@pytest.hookimpl(tryfirst=True)
def pytest_runtest_teardown() -> None:
    """Captures undo memory and live `bpy.data` ID counts before any fixture teardown runs."""
    record_pre_teardown_peak()


@pytest.fixture(scope="session")
def blender_archive(request: pytest.FixtureRequest) -> Path:
    """Returns the resolved path of the session's packed extension `.zip` archive."""
    match request.config.getoption("--blender-archive", default=None):
        case str(raw) if raw:
            return Path(raw).resolve()
        case _:
            pytest.fail("No --blender-archive configured for this Blender pytest session", pytrace=False)


@pytest.fixture
def blender_artifacts(request: pytest.FixtureRequest) -> Path:
    """Returns a per-test artifact directory under `--blender-artifacts` or `tmp_path`."""
    match request.config.getoption("--blender-artifacts", default=None):
        case str(raw) if raw:
            label = _SAFE_NODE.sub("_", request.node.name).strip("_")[:64] or "test"
            return Path(mkdtemp(prefix=f"{label}-", dir=Path(raw).resolve()))
        case _:
            temporary = request.getfixturevalue("tmp_path")
            assert isinstance(temporary, Path)
            return temporary


@pytest.fixture(scope="session")
def addon(request: pytest.FixtureRequest) -> ModuleType:
    """Returns the enabled `bl_ext.user_default.<id>` extension module loaded inside Blender."""
    explicit = request.config.getoption("--blender-extension", default=None)
    archive_option = request.config.getoption("--blender-archive", default=None)
    preferences = bpy.context.preferences
    enabled = tuple(entry.module for entry in preferences.addons if entry.module.startswith("bl_ext.")) if preferences is not None else ()
    match explicit, archive_option, enabled:
        case str(selected), _, _ if selected:
            package = selected
        case _, str(archive_path), _ if archive_path:
            package = f"bl_ext.user_default.{settled(read_manifest(Path(archive_path))).id}"
        case _, _, (only,):
            package = only
        case _:
            pytest.fail("No Blender extension specified; pass --blender-extension or --blender-archive", pytrace=False)
    match sys.modules.get(package):
        case None:
            pytest.fail(f"Extension {package} is not loaded in sys.modules", pytrace=False)
        case module if vars(module).get("__addon_enabled__") is True:
            return module
        case _:
            pytest.fail(f"Extension {package} did not finish registration", pytrace=False)


@pytest.fixture(scope="session")
def identity(addon: ModuleType) -> Iterator[Identity]:
    """Holds the installed extension's actual registration scope for the session."""
    addon.unregister()
    with ExitStack() as cleanup:
        cleanup.callback(addon.register)
        with addon.register.__self__.opened() as registered:
            yield settled(registered)


@pytest.fixture(scope="session")
def installed(addon: ModuleType) -> Callable[[str], ModuleType]:
    """Returns the importer of a module by its path inside the installed extension, `catalog` or a vendored library's `rasm.blender.render` alike."""

    def imported(name: str, /) -> ModuleType:
        return import_module(f"{addon.__name__}.{name}")

    return imported


@pytest.fixture(scope="session")
def render(addon: ModuleType) -> ModuleType:
    """Returns the `rasm.blender.render` the extension registered through, its vendored copy where it vendors one."""
    package = f"{addon.__name__}.rasm.blender"
    try:
        import_module(package)
    except ModuleNotFoundError as error:
        missing = error.name
        if missing is None or (missing != package and not package.startswith(f"{missing}.")):
            raise
        return import_module("rasm.blender.render")
    return import_module(f"{package}.render")


@pytest.fixture
def sampler(identity: Identity, camera_scene: bpy.types.Scene, render: ModuleType) -> "Iterator[PreviewSampler]":
    """Yields a compositor sampler for the camera scene and releases its preview runtime data after the case."""
    scope: AbstractContextManager[PreviewSampler] = import_module(f"{__package__}.sampling").preview_sampler(identity, camera_scene, render_module=render)
    with scope as active:
        yield active


@pytest.fixture(autouse=True)
def clean_scene(request: pytest.FixtureRequest) -> Iterator[None]:
    """Reloads the empty startup file around each in-process case and reports leaked host state."""
    if request.node.get_closest_marker("blender_subprocess") is not None:
        yield
        return
    handlers = tuple((name, entries, tuple(entries)) for name, entries in _handler_lists().items())

    def restore_handlers() -> None:
        def restored(row: tuple[str, list[object], tuple[object, ...]], /) -> None:
            _, entries, before = row
            entries[:] = before

        seq.iter(restored)(handlers)

    def reset_scene() -> None:
        try:
            _reset_scene()
        finally:
            restore_handlers()

    reset_scene()
    baseline_runtime_scenes = frozenset(scene.session_uid for scene in bpy.data.scenes if scene.is_runtime_data)
    baseline_datablocks = datablock_counts()
    measured = request.config.getoption("--blender-mode").measured
    baseline_names = frozenset((type(block).__name__, block.name_full) for block in bpy.data.all_ids) if measured else frozenset()

    def restore() -> None:
        with ExitStack() as reset:
            reset.callback(reset_scene)
            handler_leaks = tuple(
                _handler_changes(name, before_ids, after_ids) for name, entries, before in handlers if (before_ids := tuple(map(id, before))) != (after_ids := tuple(map(id, entries)))
            )
            restore_handlers()
            runtime_scenes = tuple(sorted(scene.name_full for scene in bpy.data.scenes if scene.is_runtime_data and scene.session_uid not in baseline_runtime_scenes))
            missing = baseline_names.difference((type(block).__name__, block.name_full) for block in bpy.data.all_ids) if measured else frozenset()
        reset_leaks = datablock_leaks(baseline_datablocks, datablock_counts())
        benchmark_leaks = ", ".join(f"{kind} {name!r}" for kind, name in sorted(missing))
        leaks = (
            *handler_leaks,
            *((f"runtime scenes leaked: {runtime_scenes!r}",) if runtime_scenes else ()),
            *((f"benchmark lost startup datablocks: {benchmark_leaks}",) if benchmark_leaks else ()),
            *((f"bpy.data datablocks leaked across reset: {reset_leaks}",) if reset_leaks else ()),
        )
        if leaks:
            pytest.fail("Blender host state leaked after test:\n" + "\n".join(f"  - {item}" for item in leaks), pytrace=False)

    with ExitStack() as cleanup:
        cleanup.callback(restore)
        yield


@pytest.fixture
def scene() -> bpy.types.Scene:
    """Returns the active scene of the factory-empty Blender file."""
    active = bpy.context.scene
    assert active is not None
    return active


@pytest.fixture
def camera_scene(scene: bpy.types.Scene) -> bpy.types.Scene:
    """Returns the active scene with a perspective camera and compositing enabled."""
    match scene.camera:
        case None:
            camera = bpy.data.objects.new("TestCamera", bpy.data.cameras.new("TestCamera"))
            scene.collection.objects.link(camera)
            scene.camera = camera
        case _:
            pass
    scene.render.use_compositing = True
    return scene


@pytest.fixture
def render_output_dir(tmp_path: Path) -> Iterator[Path]:
    """Points Blender's render-output preference at a fresh output directory and restores it."""
    out_dir = tmp_path / "renders"
    out_dir.mkdir()
    preferences = bpy.context.preferences
    assert preferences is not None
    prior = preferences.filepaths.render_output_directory
    preferences.filepaths.render_output_directory = str(out_dir)
    with ExitStack() as cleanup:
        cleanup.callback(setattr, preferences.filepaths, "render_output_directory", prior)
        yield out_dir


@pytest.fixture
def call_op() -> CallOp:
    """Invokes a registered extension operator by identity, key, and parameters."""

    def invoke(active: Identity, key: str, params: Mapping[str, Setting | set[str] | Option[Setting]] = MappingProxyType({}), /) -> Outcome[frozenset[str]]:
        operator = getattr(getattr(bpy.ops, active.manifest.id), key)
        return called(operator, params)

    return invoke


@pytest.fixture
def eval_effect(addon: ModuleType, scene: bpy.types.Scene) -> "Callable[[CompositorRecord, NDArray[numpy.float32], Mix], NDArray[numpy.float32]]":
    """Evaluates a compositor effect under the add-on's registration."""
    evaluate: Callable[[ModuleType, bpy.types.Scene], Callable[[CompositorRecord, NDArray[numpy.float32], Mix], NDArray[numpy.float32]]] = import_module(f"{__package__}.sampling").effect_evaluator
    return evaluate(addon, scene)


@pytest.fixture
def registered(addon: ModuleType) -> Iterator[Registered]:
    """Yields a factory registering extension rows under `addon` with guaranteed teardown."""
    with ExitStack() as stack:

        def open_rows(rows: Declarations, /) -> Identity:
            return settled(stack.enter_context(Registration(addon.__name__, rows).opened()))

        yield open_rows


@pytest.fixture
def ui_pump() -> UiPump:
    """Returns a `UiPump` bound to the active Blender window for `@pytest.mark.blender_ui` tests."""
    match bpy.app.background, bpy.context.window, bpy.context.window_manager:
        case True, _, _:
            pytest.fail("ui_pump requires Blender UI mode (--mode ui / @pytest.mark.blender_ui)", pytrace=False)
        case False, bpy.types.Window() as window, _:
            return UiPump(window=window)
        case False, _, manager if manager is not None and manager.windows:
            return UiPump(window=manager.windows[0])
        case _:
            pytest.fail("Blender has no open UI window for ui_pump", pytrace=False)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "CallOp",
    "Registered",
    "addon",
    "blender_archive",
    "blender_artifacts",
    "call_op",
    "camera_scene",
    "clean_scene",
    "eval_effect",
    "identity",
    "installed",
    "pytest_addoption",
    "pytest_collection_modifyitems",
    "pytest_configure",
    "pytest_pycollect_makeitem",
    "pytest_runtest_makereport",
    "pytest_runtest_teardown",
    "pytest_sessionfinish",
    "pytest_sessionstart",
    "registered",
    "render",
    "render_output_dir",
    "sampler",
    "scene",
    "ui_pump",
]
