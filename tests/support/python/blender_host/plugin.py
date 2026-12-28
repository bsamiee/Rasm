"""Pytest plugin loaded inside Blender: extension fixtures, scene isolation, and host test hooks."""

from collections import Counter
from collections.abc import Callable, Generator, Iterator, Mapping
from contextlib import ExitStack
from dataclasses import dataclass
import faulthandler
from importlib import import_module
import inspect
import os
from pathlib import Path
from tempfile import mkdtemp
from types import MappingProxyType, ModuleType
from typing import Protocol, TYPE_CHECKING

import bpy
from expression import Error, Ok, Option
import msgspec
import pytest

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Registration, RegistrationRow
from rasm.blender_host.archive import enabled_module, read_manifest
from rasm.blender_host.bench.cycles_log import CyclesMetrics, parse_cycles_log
from rasm.blender_host.bootstrap import collect_ui_cases
from rasm.blender_host.events import UiPump
from rasm.blender_host.pixels import safe_label
from rasm.blender_host.runner import extension_environment, GpuBackend, RunMode
from rasm.blender_host.sampling import effect_evaluator, preview_sampler, PreviewSampler
from rasm.blender_host.telemetry import datablock_counts, datablock_leaks, record_pre_teardown_peak, reset_peak
from rasm.datablocks.operators import call_operator, OperatorValue
from rasm.records.faults import Outcome
from rasm.testing.outcomes import settled

if TYPE_CHECKING:
    import numpy
    from numpy.typing import NDArray

    from rasm.compositing.effects.records import CompositorRecord, Mix

# --- [VALUES] ---------------------------------------------------------------------------

_CONSOLE = pytest.StashKey[int]()
_RENDERS = pytest.StashKey[dict[str, tuple[CyclesMetrics, ...]]]()

# --- [TYPES] ----------------------------------------------------------------------------

type Registered = Callable[[tuple[RegistrationRow, ...]], Identity]


class CallOp(Protocol):
    """Typed callable invoking a registered extension operator by identity, key, and parameters."""

    def __call__(self, active: Identity, key: str, params: Mapping[str, OperatorValue | set[str] | Option[OperatorValue]] = ..., /) -> Outcome[frozenset[str]]:
        """Calls operator `key` registered under `active` with `params`."""
        ...


class _Limit(Protocol):
    @property
    def timeout(self) -> float: ...


class _Definition(Protocol):
    @property
    def __name__(self) -> str: ...


@dataclass(frozen=True, slots=True)
class Installed:
    """Modules and definitions in the enabled extension's Python namespace."""

    package: str

    def __call__(self, name: str, /) -> ModuleType:
        """Import a module relative to the enabled extension."""
        return import_module(f"{self.package}.{name}")

    def symbol[T: _Definition](self, source: T, /) -> T:
        """Resolve a class or function in the same namespace as its registered consumers."""
        definition: T = getattr(self(source.__module__), source.__name__)
        return definition


@dataclass(frozen=True, slots=True)
class BlendFile:
    """A case-owned blend file whose native scene is acquired on each load."""

    path: Path

    def save(self) -> None:
        """Saves the current scene, exercising Blender's save handlers."""
        preferences = bpy.context.preferences
        assert preferences is not None
        with pytest.MonkeyPatch.context() as scoped:
            scoped.setattr(preferences.filepaths, "save_version", 0)
            assert bpy.ops.wm.save_as_mainfile(filepath=str(self.path)) == {"FINISHED"}

    def open(self) -> bpy.types.Scene:
        """Opens the saved file and acquires the new scene."""
        assert bpy.ops.wm.open_mainfile(filepath=str(self.path)) == {"FINISHED"}
        scene = bpy.context.scene
        assert scene is not None
        return scene

    def reload(self) -> bpy.types.Scene:
        """Round-trips the current file."""
        self.save()
        return self.open()


# --- [FIXTURES] -------------------------------------------------------------------------

# --- [EXTENSION]


@pytest.fixture(scope="session")
def blender_archive(request: pytest.FixtureRequest) -> Path:
    """Returns the resolved path of the session's packed extension `.zip` archive."""
    match request.config.getoption("--blender-archive", default=None):
        case Path() as raw:
            return raw.resolve()
        case _:
            pytest.fail("No --blender-archive configured for this Blender pytest session", pytrace=False)


@pytest.fixture
def extension_profile(tmp_path: Path, blender_archive: Path) -> Mapping[str, str]:
    """Give a child process its own extension installation and wheel directory."""
    return extension_environment(tmp_path, blender_archive, bpy.app.binary_path)


@pytest.fixture(scope="session")
def addon(request: pytest.FixtureRequest) -> ModuleType:
    """Returns the enabled extension module loaded inside Blender."""
    match request.config.getoption("--blender-extension", default=None):
        case str(selected) if selected:
            package = selected
        case _:
            archive = request.config.getoption("--blender-archive", default=None)
            extension_id = settled(read_manifest(archive)).id if isinstance(archive, Path) else None
            preferences = bpy.context.preferences
            enabled = preferences.addons if preferences is not None else ()
            matching = tuple(entry.module for entry in enabled if entry.module.startswith("bl_ext.") and (extension_id is None or entry.module.rsplit(".", maxsplit=1)[-1] == extension_id))
            match matching:
                case (only,):
                    package = only
                case _:
                    pytest.fail(f"Expected one enabled Blender extension, found {matching!r}. Select it with --blender-extension.", pytrace=False)
    match enabled_module(package):
        case Ok(module):
            return module
        case Error(faults):
            pytest.fail("\n".join(fault.message for fault in faults), pytrace=False)


@pytest.fixture(scope="session")
def identity(addon: ModuleType) -> Iterator[Identity]:
    """Holds the installed extension's actual registration scope for the session."""
    addon.unregister()
    with ExitStack() as cleanup:
        cleanup.callback(addon.register)
        yield settled(cleanup.enter_context(addon.register.__self__.opened()))


@pytest.fixture(scope="session")
def installed(addon: ModuleType) -> Installed:
    """Imports application and library modules from the installed extension."""
    return Installed(addon.__name__)


@pytest.fixture
def registered(addon: ModuleType) -> Iterator[Registered]:
    """Yields a factory registering extension rows under `addon` with guaranteed teardown."""
    with ExitStack() as stack:

        def open_rows(rows: tuple[RegistrationRow, ...], /) -> Identity:
            return settled(stack.enter_context(Registration(addon.__name__, rows).opened()))

        yield open_rows


@pytest.fixture
def call_op() -> CallOp:
    """Invokes a registered extension operator by identity, key, and parameters."""

    def invoke(active: Identity, key: str, params: Mapping[str, OperatorValue | set[str] | Option[OperatorValue]] = MappingProxyType({}), /) -> Outcome[frozenset[str]]:
        operator = getattr(getattr(bpy.ops, active.manifest.id), key)
        return call_operator(operator, params)

    return invoke


# --- [SCENES]


@pytest.fixture(autouse=True)
def clean_scene(request: pytest.FixtureRequest) -> Iterator[None]:
    """Reloads the empty startup file around each in-process case and reports leaked host state."""
    match request.node.get_closest_marker("blender_subprocess"):
        case None:
            pass
        case _:
            yield
            return
    handlers = {name: (entries, tuple(entries)) for name in dir(bpy.app.handlers) if not name.startswith("_") and isinstance(entries := getattr(bpy.app.handlers, name), list)}

    def restore_handlers() -> None:
        for entries, before in handlers.values():
            entries[:] = before

    def reset_scene() -> None:
        restore_handlers()
        try:
            _reset_scene()
        finally:
            restore_handlers()

    reset_scene()
    baseline_runtime_scenes = frozenset(scene.session_uid for scene in bpy.data.scenes if scene.is_runtime_data)
    measured = request.config.getoption("--blender-mode").measured
    baseline_names = Counter((type(block).__name__, block.name_full) for block in bpy.data.all_ids) if measured else Counter()
    baseline_datablocks = Counter(kind for kind, _ in baseline_names.elements()) if measured else datablock_counts()

    try:
        yield
    finally:
        with ExitStack() as reset:
            reset.callback(reset_scene)
            handler_leaks = tuple(
                _handler_changes(name, before_ids, after_ids) for name, (entries, before) in handlers.items() if (before_ids := tuple(map(id, before))) != (after_ids := tuple(map(id, entries)))
            )
            runtime_scenes = tuple(sorted(scene.name_full for scene in bpy.data.scenes if scene.is_runtime_data and scene.session_uid not in baseline_runtime_scenes))
            missing = baseline_names - Counter((type(block).__name__, block.name_full) for block in bpy.data.all_ids) if measured else Counter()
        reset_leaks = datablock_leaks(baseline_datablocks, datablock_counts())
        leaks = (
            *handler_leaks,
            *((f"runtime scenes leaked: {runtime_scenes!r}",) if runtime_scenes else ()),
            *(("benchmark lost startup datablocks: " + ", ".join(f"{kind} {name!r}" for kind, name in sorted(missing)),) if missing else ()),
            *((f"bpy.data datablocks leaked across reset: {reset_leaks}",) if reset_leaks else ()),
        )
        if leaks:
            pytest.fail("Blender host state leaked after test:\n" + "\n".join(f"  - {item}" for item in leaks), pytrace=False)


def _reset_scene() -> None:
    match bpy.ops.wm.read_homefile(use_empty=True, use_factory_startup=True), bpy.context.scene:
        case status, bpy.types.Scene() as scene if status == {"FINISHED"}:
            scene.frame_set(1)
        case status, _:
            pytest.fail(f"Could not load an empty Blender scene ({status!r})", pytrace=False)


def _handler_changes(name: str, before: tuple[int, ...], after: tuple[int, ...], /) -> str:
    original, current = Counter(before), Counter(after)
    added, removed = (sum(delta.values()) for delta in (current - original, original - current))
    return f"handlers.{name}: +{added} leaked, -{removed} removed" if added or removed else f"handlers.{name}: reordered"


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
def blend_file(tmp_path: Path) -> BlendFile:
    """Allocates a separate file path for each native scene lifecycle."""
    return BlendFile(tmp_path / "scene.blend")


@pytest.fixture
def ui_pump() -> UiPump:
    """Returns a `UiPump` bound to the active Blender window for `@pytest.mark.blender_ui` tests."""
    if bpy.app.background:
        pytest.fail("ui_pump requires Blender UI mode (--mode ui / @pytest.mark.blender_ui)", pytrace=False)
    return UiPump()


# --- [RENDERING]


@pytest.fixture
def blender_artifacts(request: pytest.FixtureRequest) -> Path:
    """Returns a per-test artifact directory under `--blender-artifacts` or `tmp_path`."""
    match request.config.getoption("--blender-artifacts", default=None):
        case Path() as folder:
            label = safe_label(request.node.name, separator="_", fallback="test", limit=64)
            return Path(mkdtemp(prefix=f"{label}-", dir=folder.resolve()))
        case _:
            temporary = request.getfixturevalue("tmp_path")
            assert isinstance(temporary, Path)
            return temporary


@pytest.fixture
def render_output_dir(tmp_path: Path) -> Iterator[Path]:
    """Points Blender's render-output preference at a fresh output directory and restores it."""
    out_dir = tmp_path / "renders"
    out_dir.mkdir()
    preferences = bpy.context.preferences
    assert preferences is not None
    with pytest.MonkeyPatch.context() as scoped:
        scoped.setattr(preferences.filepaths, "render_output_directory", str(out_dir))
        yield out_dir


@pytest.fixture
def sampler(identity: Identity, camera_scene: bpy.types.Scene) -> Iterator[PreviewSampler]:
    """Holds one compositor sampler in the same module namespace as the registered effect types."""
    with preview_sampler(identity, camera_scene) as active:
        yield active


@pytest.fixture
def eval_effect(addon: ModuleType, scene: bpy.types.Scene) -> "Callable[[CompositorRecord, NDArray[numpy.float32], Mix], NDArray[numpy.float32]]":
    """Evaluates a compositor effect under the add-on's registration."""
    return effect_evaluator(addon, scene)


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def pytest_addoption(parser: pytest.Parser, pluginmanager: pytest.PytestPluginManager) -> None:
    """Registers Blender host test options on the pytest CLI parser."""
    match pluginmanager.is_blocked("timeout"):
        case True:
            parser.addini("timeout", "Test-only deadline, inactive in benchmark mode", type="string")
        case False:
            pass
    group = parser.getgroup("blender", "In-Blender host testing options")
    group.addoption("--blender-archive", type=Path, help="Path to the packed Blender extension .zip archive installed for this session.")
    group.addoption("--blender-extension", action="store", default=None, help="Fully-qualified enabled extension module name (bl_ext.user_default.<id>).")
    group.addoption("--blender-artifacts", type=Path, help="Directory for test artifacts and failure evidence dumps.")
    group.addoption("--blender-mode", action="store", type=RunMode, default=RunMode.HEADLESS, choices=tuple(RunMode), help="Host execution mode active inside Blender.")
    group.addoption("--blender-gpu-backend", action="store", type=GpuBackend, default=None, choices=tuple(GpuBackend), help="GPU backend passed to Blender.")
    group.addoption(
        "--blender-share", nargs=2, type=int, default=(0, 1), metavar=("INDEX", "COUNT"), help="Share of the collected test files this session runs, by its index among a count of sessions."
    )


def pytest_configure(config: pytest.Config) -> None:
    """Registers host-specific markers and verifies benchmark measurement isolation."""
    config.addinivalue_line("markers", "blender_ui: tests requiring a Blender UI window (--enable-event-simulate --no-window-focus)")
    config.addinivalue_line("markers", "blender_subprocess: tests launching an isolated Blender subprocess boundary")
    config.addinivalue_line("markers", "blender_gpu: benchmarks requiring an explicit hardware graphics backend")
    config.addinivalue_line("markers", "blender_replay: save the current blend file to blender_artifacts when the case fails")
    config.stash[_CONSOLE] = os.dup(2)
    if isinstance(folder := config.getoption("--blender-artifacts"), Path):
        folder.mkdir(parents=True, exist_ok=True)
    match config.getoption("--blender-mode"):
        case RunMode(measured=True) if active := tuple(name for name in ("randomly", "timeout") if config.pluginmanager.has_plugin(name)):
            raise pytest.UsageError(f"Blender benchmarks must disable measurement-distorting plugins: {active!r}")
        case _:
            pass


@pytest.hookimpl(wrapper=True, optionalhook=True)
def pytest_timeout_set_timer(item: pytest.Item, settings: _Limit) -> Generator[None, object, object]:
    """Ends Blender with every thread's stack once a test runs to twice its limit, where native code has kept the interpreter from raising the timeout."""
    faulthandler.dump_traceback_later(2 * settings.timeout, exit=True, file=item.config.stash[_CONSOLE])
    return (yield)


@pytest.hookimpl(wrapper=True, optionalhook=True)
def pytest_timeout_cancel_timer() -> Generator[None, object, object]:
    """Disarms the watch as the test ends."""
    faulthandler.cancel_dump_traceback_later()
    return (yield)


@pytest.hookimpl(tryfirst=True)
def pytest_pycollect_makeitem(collector: pytest.Module | pytest.Class, name: str, obj: object) -> list[pytest.Function] | None:
    """Collects marked generator tests for the timer-driven host rather than pytest's synchronous call protocol."""
    function = obj.__func__ if isinstance(obj, staticmethod | classmethod) else obj
    if not (inspect.isgeneratorfunction(function) and collector.istestfunction(obj, name) and getattr(function, "__test__", True)):
        return None
    item = pytest.Function.from_parent(collector, name=name)
    return collect_ui_cases(collector, name, function) if item.get_closest_marker("blender_ui") is not None else None


def pytest_collection_modifyitems(config: pytest.Config, items: list[pytest.Item]) -> None:
    """Selects the cases of the session's share of test files and of the mode's window kind, which `-m` narrows and never widens, and excludes GPU-only cases without a hardware backend."""
    windowed = not bpy.app.background
    gpu = config.getoption("--blender-gpu-backend") is not None
    share, count = config.getoption("--blender-share")
    files = {path: at % count for at, path in enumerate(sorted({item.path for item in items}))}
    kept = {item: files[item.path] == share and (item.get_closest_marker("blender_ui") is not None) == windowed and (gpu or item.get_closest_marker("blender_gpu") is None) for item in items}
    config.hook.pytest_deselected(items=[item for item, keep in kept.items() if not keep])
    items[:] = [item for item, keep in kept.items() if keep]


def pytest_sessionstart(session: pytest.Session) -> None:
    """Resets the session-scoped pre-teardown peak accumulator and the render rows of each node."""
    reset_peak()
    session.config.stash[_RENDERS] = {}


@pytest.hookimpl(wrapper=True)
def pytest_runtest_makereport(item: pytest.Item) -> Generator[None, pytest.TestReport, pytest.TestReport]:
    """Keeps Cycles render metrics and any requested failure replay before scene teardown."""
    report = yield
    if report.when != "call":
        return report
    arguments = item.funcargs if isinstance(item, pytest.Function) else {}
    if report.failed and item.get_closest_marker("blender_replay") is not None:
        match arguments.get("blender_artifacts"):
            case Path() as folder:
                replay = folder / "failed.blend"
                try:
                    status = bpy.ops.wm.save_as_mainfile(filepath=str(replay), copy=True)
                    detail = str(replay) if "FINISHED" in status else f"Save copy returned {status!r}"
                except (OSError, ReferenceError, RuntimeError, ValueError) as error:
                    detail = str(error)
                report.sections.append(("Blender replay", detail))
            case _:
                report.sections.append(("Blender replay", "Request the blender_artifacts fixture to keep a replay file."))
    renders = tuple(row for stream in ("stderr", "stdout") for row in parse_cycles_log("".join(content for name, content in report.sections if name == f"Captured {stream} call")))
    if renders:
        match arguments.get("benchmark"):
            case object(stats=object(iterations=int(iterations), stats=object(data=[_, *_] as rounds))) if iterations > 0:
                item.config.stash[_RENDERS][item.nodeid] = renders[-len(rounds) * iterations :]
            case _:
                item.config.stash[_RENDERS][item.nodeid] = renders
    return report


def pytest_sessionfinish(session: pytest.Session, exitstatus: int) -> None:
    """Writes each node's render rows to `metrics.json` under `--blender-artifacts`, and passes a share of several that holds no case."""
    if isinstance(folder := session.config.getoption("--blender-artifacts"), Path):
        (folder / "metrics.json").write_bytes(msgspec.json.format(msgspec.json.encode({"render": session.config.stash.get(_RENDERS, {})}), indent=2) + b"\n")
    if exitstatus == pytest.ExitCode.NO_TESTS_COLLECTED and session.config.getoption("--blender-share")[1] > 1:
        session.exitstatus = pytest.ExitCode.OK


@pytest.hookimpl(tryfirst=True)
def pytest_runtest_teardown() -> None:
    """Captures undo memory and live `bpy.data` ID counts before any fixture teardown runs."""
    record_pre_teardown_peak()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BlendFile", "CallOp", "Installed", "Registered"]
