"""Pytest plugin loaded inside Blender: extension fixtures, scene isolation, datablock leak detection, and UI event pumping."""

from collections import Counter
from collections.abc import Callable, Generator, Iterator, Mapping
from contextlib import ExitStack
from dataclasses import dataclass
from pathlib import Path
import re
import sys
from time import monotonic
from types import MappingProxyType, ModuleType, TracebackType

import bpy
import psutil
import pytest

from rasm_blender_testing.archive import read_manifest
from rasm_extension.data import Declarations, Identity, Registration
from rasm_testing import settled

if sys.platform != "win32":
    import resource

# --- [TYPES] ----------------------------------------------------------------------------

type Registered = Callable[[Declarations], Identity]

# --- [CONSTANTS] ------------------------------------------------------------------------

_SAFE_NODE = re.compile(r"[^A-Za-z0-9_.-]+")

# --- [MODELS] ---------------------------------------------------------------------------


@dataclass(frozen=True, slots=True)
class PeakTelemetry:
    """High-water memory, undo, and `bpy.data` ID counts captured before scene teardown."""

    ru_maxrss_bytes: int = 0
    undo_memory_bytes: int = 0
    datablock_counts: Mapping[str, int] = MappingProxyType({})
    phys_footprint_bytes: int | None = None
    peak_nodeid: str = ""


@dataclass(slots=True)
class _PeakHolder:
    snapshot: PeakTelemetry = PeakTelemetry()


_PEAK = _PeakHolder()


@dataclass(frozen=True, slots=True)
class UiPump:
    """Timer-driven event pump for `@pytest.mark.blender_ui` generator tests inside Blender's main loop."""

    window: bpy.types.Window

    @staticmethod
    def step(count: int = 1, /, *, interval: float = 0.0) -> Generator[float]:
        """Yields control back to Blender's main loop for `count` passes."""
        for _ in range(count):
            yield interval

    @staticmethod
    def until(ready: Callable[[], bool], /, *, timeout: float = 5.0, interval: float = 0.0, describe: Callable[[], object] | None = None) -> Generator[float]:
        """Pumps Blender's main loop until `ready()` returns true or `timeout` seconds elapse."""
        deadline = monotonic() + timeout
        while not ready():
            if monotonic() >= deadline:
                state = "" if describe is None else f": {describe()!r}"
                pytest.fail(f"UI condition timed out after {timeout:.2f}s{state}", pytrace=False)
            yield interval

    def area(self, space_type: str = "VIEW_3D", /) -> tuple[bpy.types.Area, bpy.types.Region]:
        """Returns the first area matching `space_type` and its `WINDOW` region on the active window."""
        screen = self.window.screen
        area = next((candidate for candidate in screen.areas if candidate.type == space_type), None)
        if area is None:
            pytest.fail(f"Active screen holds no {space_type} area", pytrace=False)
        region = next((candidate for candidate in area.regions if candidate.type == "WINDOW"), None)
        if region is None:
            pytest.fail(f"{space_type} area holds no WINDOW region", pytrace=False)
        return area, region

    def wait_shader_compilation(self, /, *, timeout: float = 30.0, interval: float = 0.01) -> Generator[float]:
        """Pumps Blender's main loop until deferred EEVEE/viewport shader compilation finishes."""
        yield from self.until(lambda: not bpy.app.is_job_running("SHADER_COMPILATION"), timeout=timeout, interval=interval, describe=lambda: "SHADER_COMPILATION still active")


# --- [OPERATIONS] -----------------------------------------------------------------------


def peak_rss_bytes() -> int:
    """Returns process peak resident set size in bytes via `resource.getrusage` (Darwin/Linux) or `psutil` fallback."""
    if sys.platform == "darwin":
        return max(int(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss), int(resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss))
    if sys.platform == "linux":
        return max(int(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss), int(resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss)) * 1024
    return int(psutil.Process().memory_info().rss)


def record_pre_teardown_peak(nodeid: str = "") -> PeakTelemetry:
    """Samples peak `ru_maxrss`, `bpy.app.memory_usage_undo()`, and live `bpy.data` ID counts before teardown resets the scene."""
    current_rss = peak_rss_bytes()
    current_undo = int(bpy.app.memory_usage_undo())
    current_counts = datablock_counts()
    prior = _PEAK.snapshot
    grew_rss = current_rss > prior.ru_maxrss_bytes
    kept_counts = current_counts if sum(current_counts.values()) >= sum(prior.datablock_counts.values()) else prior.datablock_counts
    _PEAK.snapshot = PeakTelemetry(
        ru_maxrss_bytes=max(prior.ru_maxrss_bytes, current_rss),
        undo_memory_bytes=max(prior.undo_memory_bytes, current_undo),
        datablock_counts=kept_counts,
        phys_footprint_bytes=prior.phys_footprint_bytes,
        peak_nodeid=nodeid if (grew_rss and nodeid) else prior.peak_nodeid,
    )
    return _PEAK.snapshot


def peak_telemetry() -> PeakTelemetry:
    """Returns the highest pre-teardown memory, undo, and `bpy.data` ID snapshot recorded in this session."""
    return _PEAK.snapshot


def _handler_lists() -> Mapping[str, list[object]]:
    return {name: value for name in dir(bpy.app.handlers) if not name.startswith("_") and isinstance(value := getattr(bpy.app.handlers, name), list)}


def datablock_counts() -> Mapping[str, int]:
    """Counts live datablocks in `bpy.data.all_ids` grouped by concrete RNA type name."""
    return MappingProxyType(Counter(type(block).__name__ for block in bpy.data.all_ids))


class _NoDatablockLeaks:
    """Context manager asserting no net `bpy.data` datablocks remain allocated on normal exit."""

    __slots__ = ("_before", "_label")

    def __init__(self, label: str, /) -> None:
        self._label = label
        self._before: Mapping[str, int] = MappingProxyType({})

    def __enter__(self) -> None:
        self._before = datablock_counts()

    def __exit__(self, exc_type: type[BaseException] | None, _exc: BaseException | None, _tb: TracebackType | None) -> None:
        if exc_type is not None:
            return
        after = datablock_counts()
        leaked = {kind: after[kind] - self._before.get(kind, 0) for kind in after if after[kind] > self._before.get(kind, 0)}
        if leaked:
            summary = ", ".join(f"{kind}=+{delta}" for kind, delta in sorted(leaked.items()))
            pytest.fail(f"{self._label}: leaked bpy.data datablocks: {summary}", pytrace=False)


def no_datablock_leaks(*, label: str = "bpy.data") -> _NoDatablockLeaks:
    """Returns a context manager asserting that no net `bpy.data` datablocks remain allocated on normal exit."""
    return _NoDatablockLeaks(label)


def _reset_scene() -> None:
    bpy.ops.wm.read_homefile(use_empty=True, use_factory_startup=True)
    if bpy.context.scene is not None:
        bpy.context.scene.frame_set(1)


def _drain_leaked_handlers(baseline: Mapping[str, tuple[object, ...]], /) -> tuple[str, ...]:
    leaks: list[str] = []
    for name, entries in _handler_lists().items():
        prior = baseline.get(name, ())
        extra = tuple(entry for entry in entries if entry not in prior)
        if extra:
            leaks.append(f"handlers.{name}: +{len(extra)} leaked ({extra!r})")
            entries[:] = [entry for entry in entries if entry in prior]
    return tuple(leaks)


def _collect_datablock_leaks(baseline: Mapping[str, int], /) -> tuple[str, ...]:
    after = datablock_counts()
    leaked = {kind: after[kind] - baseline.get(kind, 0) for kind in after if after[kind] > baseline.get(kind, 0)}
    return () if not leaked else (f"bpy.data datablocks leaked across reset: {', '.join(f'{kind}=+{delta}' for kind, delta in sorted(leaked.items()))}",)


def _extension_package(config: pytest.Config) -> str:
    explicit = config.getoption("--blender-extension", default=None)
    if isinstance(explicit, str) and explicit:
        return explicit
    archive_option = config.getoption("--blender-archive", default=None)
    if isinstance(archive_option, str) and archive_option:
        manifest = settled(read_manifest(Path(archive_option)))
        return f"bl_ext.user_default.{manifest.id}"
    preferences = bpy.context.preferences
    if preferences is not None:
        enabled = tuple(entry.module for entry in preferences.addons if entry.module.startswith("bl_ext."))
        if len(enabled) == 1:
            return enabled[0]
    pytest.fail("No Blender extension specified; pass --blender-extension or --blender-archive", pytrace=False)


# --- [COMPOSITION] ----------------------------------------------------------------------


def pytest_addoption(parser: pytest.Parser) -> None:
    """Registers Blender host test options on the pytest CLI parser."""
    group = parser.getgroup("blender", "In-Blender host testing options")
    group.addoption("--blender-archive", action="store", default=None, help="Path to the packed Blender extension .zip archive installed for this session.")
    group.addoption("--blender-extension", action="store", default=None, help="Fully-qualified enabled extension module name (bl_ext.user_default.<id>).")
    group.addoption("--blender-artifacts", action="store", default=None, help="Directory for test artifacts and failure evidence dumps.")
    group.addoption("--blender-mode", action="store", default="headless", choices=("headless", "ui", "bench", "viewport"), help="Host execution mode active inside Blender.")
    group.addoption("--blender-gpu-backend", action="store", default=None, choices=("metal", "vulkan", "opengl"), help="GPU backend passed to Blender.")


def pytest_configure(config: pytest.Config) -> None:
    """Registers `blender_ui` and `blender_subprocess` markers."""
    config.addinivalue_line("markers", "blender_ui: tests requiring a Blender UI window (--enable-event-simulate --no-window-focus)")
    config.addinivalue_line("markers", "blender_subprocess: tests launching an isolated Blender subprocess boundary")


def pytest_sessionstart(session: pytest.Session) -> None:
    """Resets the session-scoped pre-teardown peak memory accumulator."""
    _PEAK.snapshot = PeakTelemetry(peak_nodeid=session.name)


@pytest.hookimpl(tryfirst=True)
def pytest_runtest_teardown(item: pytest.Item) -> None:
    """Captures peak RSS, undo memory, and live `bpy.data` ID counts before any fixture teardown runs."""
    record_pre_teardown_peak(item.nodeid)


@pytest.fixture(scope="session")
def blender_archive(request: pytest.FixtureRequest) -> Path:
    """Returns the resolved path of the session's packed extension `.zip` archive."""
    raw = request.config.getoption("--blender-archive", default=None)
    if not isinstance(raw, str) or not raw:
        pytest.fail("No --blender-archive configured for this Blender pytest session", pytrace=False)
    return Path(raw).resolve()


@pytest.fixture
def blender_artifacts(request: pytest.FixtureRequest, tmp_path: Path) -> Path:
    """Returns a per-test artifact directory under `--blender-artifacts` or `tmp_path`."""
    raw = request.config.getoption("--blender-artifacts", default=None)
    if not isinstance(raw, str) or not raw:
        return tmp_path
    folder = Path(raw).resolve() / (_SAFE_NODE.sub("_", request.node.nodeid).strip("_") or "test")
    folder.mkdir(parents=True, exist_ok=True)
    return folder


@pytest.fixture(scope="session")
def addon(request: pytest.FixtureRequest) -> ModuleType:
    """Returns the enabled `bl_ext.user_default.<id>` extension module loaded inside Blender."""
    package = _extension_package(request.config)
    module = sys.modules.get(package)
    if module is None:
        pytest.fail(f"Extension {package} is not loaded in sys.modules", pytrace=False)
    if vars(module).get("__addon_enabled__") is not True:
        pytest.fail(f"Extension {package} did not finish registration", pytrace=False)
    return module


@pytest.fixture(scope="session")
def identity(addon: ModuleType) -> Identity:
    """Returns the settled `Identity` of the session's enabled extension."""
    return settled(Identity.read(addon.__name__))


@pytest.fixture(autouse=True)
def clean_scene(request: pytest.FixtureRequest) -> Iterator[None]:
    """Resets Blender to a clean empty startup file before and after each test and asserts zero leaked handlers, runtime scenes, or datablocks."""
    if request.node.get_closest_marker("blender_subprocess") is not None:
        yield
        return
    _reset_scene()
    baseline_handlers = {name: tuple(entries) for name, entries in _handler_lists().items()}
    baseline_runtime_scenes = frozenset(scene.session_uid for scene in bpy.data.scenes if scene.is_runtime_data)
    baseline_datablocks = datablock_counts()
    leaks: list[str] = []
    try:
        yield
    finally:
        record_pre_teardown_peak(request.node.nodeid)
        leaks.extend(_drain_leaked_handlers(baseline_handlers))
        runtime_scenes = tuple(scene.name for scene in bpy.data.scenes if scene.is_runtime_data and scene.session_uid not in baseline_runtime_scenes)
        if runtime_scenes:
            leaks.append(f"runtime scenes leaked: {runtime_scenes!r}")
        _reset_scene()
        leaks.extend(_collect_datablock_leaks(baseline_datablocks))
    if leaks:
        pytest.fail("Blender host state leaked after test:\n" + "\n".join(f"  - {item}" for item in leaks), pytrace=False)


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
    if bpy.app.background:
        pytest.fail("ui_pump requires Blender UI mode (--mode ui / @pytest.mark.blender_ui)", pytrace=False)
    manager = bpy.context.window_manager
    if manager is None or not manager.windows:
        pytest.fail("Blender has no open UI window for ui_pump", pytrace=False)
    return UiPump(window=manager.windows[0])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "PeakTelemetry",
    "Registered",
    "UiPump",
    "addon",
    "blender_archive",
    "blender_artifacts",
    "clean_scene",
    "datablock_counts",
    "identity",
    "no_datablock_leaks",
    "peak_rss_bytes",
    "peak_telemetry",
    "pytest_addoption",
    "pytest_configure",
    "pytest_runtest_teardown",
    "pytest_sessionstart",
    "record_pre_teardown_peak",
    "registered",
    "ui_pump",
]
