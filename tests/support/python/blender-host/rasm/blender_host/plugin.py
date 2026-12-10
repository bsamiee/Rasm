"""Pytest plugin loaded inside Blender: extension fixtures, scene isolation, datablock leak detection, and UI event pumping."""

from collections import Counter
from collections.abc import Callable, Collection, Generator, Iterator, Mapping
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass, field
from importlib import import_module
import inspect
from pathlib import Path
import re
import sys
from time import monotonic
from types import MappingProxyType, ModuleType, TracebackType
from typing import Literal, Protocol

import bpy
from expression import Option
import msgspec
import numpy as np
import numpy.typing as npt
import psutil
import pytest

from rasm.blender_host.archive import read_manifest
from rasm.testing import settled
from rasm.testing.bench import darwin_counters
from rasm_extension.commands.operators import called, Setting
from rasm_extension.data import Declarations, Identity, Registration, Snapshot
from rasm_extension.render import CompositorEffect, CompositorRecord, Entry, Mix, PreviewScene
from rasm_records import Outcome

# --- [TYPES] ----------------------------------------------------------------------------

type Registered = Callable[[Declarations], Identity]


class CallOp(Protocol):
    """Typed callable invoking a registered extension operator by identity, key, and parameters."""

    def __call__(self, active: Identity, key: str, params: Mapping[str, Setting | set[str] | Option[Setting]] = ..., /) -> Outcome[frozenset[str]]:
        """Calls operator `key` registered under `active` with `params`."""
        ...


# --- [CONSTANTS] ------------------------------------------------------------------------

_SAFE_NODE = re.compile(r"[^A-Za-z0-9_.-]+")

# --- [MODELS] ---------------------------------------------------------------------------


class PeakTelemetry(msgspec.Struct, frozen=True, kw_only=True):
    """High-water memory, undo, and `bpy.data` ID counts captured before scene teardown."""

    ru_maxrss_bytes: int = 0
    undo_memory_bytes: int = 0
    datablock_counts: Mapping[str, int] = MappingProxyType({})
    phys_footprint_bytes: int | None = None
    interval_max_phys_footprint_bytes: int | None = None
    peak_nodeid: str = ""


@dataclass(slots=True)
class _PeakHolder:
    snapshot: PeakTelemetry = field(default_factory=PeakTelemetry)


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


@dataclass(frozen=True, slots=True, eq=False)
class PreviewSampler:
    """A preview service bound to one registration and source scene, including vendored extension modules."""

    identity: Identity = field(compare=False, repr=False)
    scene: bpy.types.Scene = field(compare=False, repr=False)
    preview: PreviewScene = field(compare=False, repr=False)
    render_module: ModuleType = field(compare=False, repr=False)

    # --- [DEVICE]

    @property
    def runtime(self) -> bpy.types.Scene:
        """Reused runtime scene allocated by the preview service."""
        return settled(self.preview.scene.created(self.identity, bpy.data.scenes.new, "Preview"))

    def device(self, device: Literal["CPU", "GPU"], /) -> None:
        """Sets compositor device on the source and reused runtime scene."""
        self.scene.render.compositor_device = device
        self.runtime.render.compositor_device = device

    # --- [SAMPLE]

    def _render_stack(self, entries: tuple[bpy.types.SceneCompositorEffect, ...], plane: npt.NDArray[np.float32], viewpoint: object | None, /) -> npt.NDArray[np.float32]:
        if viewpoint is None:
            return settled(self.preview.sampled(self.identity, self.scene, entries, plane))
        render = self.render_module
        lighting = render.PreviewLighting()
        prepared = settled(lighting.prepared())
        stack = render.PreviewStack(routed=tuple(render.RoutedEntry(entry=entry, group=entry.node_group) for entry in entries if entry.node_group is not None))
        staging = render.Staging(source=self.scene, input=plane, world=prepared[0], sun=lighting.sun, stack=stack, viewpoint=viewpoint)
        return settled(self.preview.rendered(self.identity, staging)).plane[..., : plane.shape[2]]

    def __call__(self, entries: tuple[bpy.types.SceneCompositorEffect, ...], plane: npt.NDArray[np.float32], /, *, alpha: bool = False, viewpoint: object | None = None) -> npt.NDArray[np.float32]:
        """Samples production compositor entries with optional viewpoint and true alpha readback."""
        contiguous = np.ascontiguousarray(plane, dtype=np.float32)
        result = self._render_stack(entries, contiguous, viewpoint)
        if not alpha or contiguous.shape[2] < 4:
            return result
        result = result.copy()
        probe_tree = _alpha_probe_group()
        probe_entry = self.scene.compositor_effects.new(probe_tree.name)
        probe_entry.node_group = probe_tree
        try:
            alpha_plane = self._render_stack((*entries, probe_entry), contiguous, viewpoint)
            result[..., 3] = alpha_plane[..., 0]
            return result
        finally:
            self.scene.compositor_effects.remove(probe_entry)
            bpy.data.node_groups.remove(probe_tree)


# --- [OPERATIONS] -----------------------------------------------------------------------


def peak_rss_bytes() -> int:
    """Returns process peak resident or physical memory in bytes across Darwin, Linux, and Windows."""
    match sys.platform:
        case "darwin":
            counters = darwin_counters()
            return counters.lifetime_max_phys_footprint if counters is not None else int(psutil.Process().memory_info().rss)
        case "linux":
            status = Path("/proc/self/status").read_text(encoding="utf-8")
            hwm = next((int(line.split()[1]) * 1024 for line in status.splitlines() if line.startswith("VmHWM:")), None)
            return int(psutil.Process().memory_info().rss) if hwm is None else hwm
        case _:
            return int(psutil.Process().memory_info().rss)


def _max_optional(left: int | None, right: int | None) -> int | None:
    values = tuple(value for value in (left, right) if value is not None)
    return max(values) if values else None


def record_pre_teardown_peak(nodeid: str = "") -> PeakTelemetry:
    """Samples peak `ru_maxrss`, Darwin `phys_footprint`, `bpy.app.memory_usage_undo()`, and live `bpy.data` ID counts before teardown resets the scene."""
    current_rss = peak_rss_bytes()
    current_undo = int(bpy.app.memory_usage_undo())
    current_counts = datablock_counts()
    counters = darwin_counters()
    prior = _PEAK.snapshot
    grew_rss = current_rss > prior.ru_maxrss_bytes
    kept_counts = current_counts if sum(current_counts.values()) >= sum(prior.datablock_counts.values()) else prior.datablock_counts
    _PEAK.snapshot = PeakTelemetry(
        ru_maxrss_bytes=max(prior.ru_maxrss_bytes, current_rss),
        undo_memory_bytes=max(prior.undo_memory_bytes, current_undo),
        datablock_counts=kept_counts,
        phys_footprint_bytes=_max_optional(prior.phys_footprint_bytes, None if counters is None else counters.lifetime_max_phys_footprint),
        interval_max_phys_footprint_bytes=_max_optional(prior.interval_max_phys_footprint_bytes, None if counters is None else counters.interval_max_phys_footprint),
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


def _datablock_leaks(before: Mapping[str, int], after: Mapping[str, int], /, *, ignore: Collection[str] = ()) -> str:
    return ", ".join(f"{kind}=+{delta}" for kind in sorted(after) if kind not in ignore if (delta := after[kind] - before.get(kind, 0)) > 0)


def assert_no_datablock_leaks(before: Mapping[str, int], after: Mapping[str, int], /, *, label: str = "bpy.data", ignore: Collection[str] = ()) -> None:
    """Fails immediately if `after` holds more non-excluded datablocks of any RNA kind than `before`."""
    if summary := _datablock_leaks(before, after, ignore=ignore):
        pytest.fail(f"{label}: leaked bpy.data datablocks: {summary}", pytrace=False)


class _NoDatablockLeaks:
    """Context manager asserting no net non-excluded Blender IDs remain on normal exit."""

    __slots__ = ("_before", "_ignore", "_label")

    def __init__(self, label: str, ignore: Collection[str], /) -> None:
        self._label = label
        self._ignore = frozenset(ignore)
        self._before: Mapping[str, int] = MappingProxyType({})

    def __enter__(self) -> None:
        self._before = datablock_counts()

    def __exit__(self, exc_type: type[BaseException] | None, _exc: BaseException | None, _tb: TracebackType | None) -> None:
        if exc_type is None:
            assert_no_datablock_leaks(self._before, datablock_counts(), label=self._label, ignore=self._ignore)


def no_datablock_leaks(*, label: str = "bpy.data", ignore: Collection[str] = ()) -> _NoDatablockLeaks:
    """Returns a scope asserting that no net non-excluded Blender IDs remain on normal exit."""
    return _NoDatablockLeaks(label, ignore)


def _alpha_probe_group() -> bpy.types.NodeTree:
    tree = bpy.data.node_groups.new("Alpha Probe", "CompositorNodeTree")
    assert tree is not None
    interface = tree.interface
    assert interface is not None
    for direction in ("INPUT", "OUTPUT"):
        socket = interface.new_socket(name="Image", in_out=direction)
        settled(Snapshot.of(type(socket), {("socket_type",): bpy.types.NodeSocketColor.__name__}).apply(socket).outcome)
    src = tree.nodes.new("NodeGroupInput")
    sep = tree.nodes.new("CompositorNodeSeparateColor")
    comb = tree.nodes.new("CompositorNodeCombineColor")
    dst = tree.nodes.new("NodeGroupOutput")
    tree.links.new(src.outputs["Image"], sep.inputs["Image"])
    for channel in ("Red", "Green", "Blue"):
        tree.links.new(sep.outputs["Alpha"], comb.inputs[channel])
    tree.links.new(comb.outputs["Image"], dst.inputs["Image"])
    return tree


@contextmanager
def preview_sampler(identity: Identity, scene: bpy.types.Scene, /, *, render_module: ModuleType | None = None) -> Generator[PreviewSampler]:
    """Opens a production preview sampler, releasing its runtime scenes on teardown."""
    render = import_module("rasm_extension.render") if render_module is None else render_module
    preview = render.PreviewScene()
    sampler = PreviewSampler(identity=identity, scene=scene, preview=preview, render_module=render)
    try:
        yield sampler
    finally:
        record_pre_teardown_peak()
        held = tuple(block for block, _ in preview.scene.held(identity))
        if held:
            bpy.data.batch_remove(ids=held)


def _reset_scene() -> None:
    bpy.ops.wm.read_homefile(use_empty=True, use_factory_startup=True)
    if bpy.context.scene is not None:
        bpy.context.scene.frame_set(1)


def _drain_leaked_handlers(baseline: Mapping[str, tuple[object, ...]], /) -> tuple[str, ...]:
    def _drain(name: str, entries: list[object]) -> str | None:
        prior = baseline.get(name, ())
        extra = tuple(entry for entry in entries if entry not in prior)
        if not extra:
            return None
        entries[:] = [entry for entry in entries if entry in prior]
        return f"handlers.{name}: +{len(extra)} leaked ({extra!r})"

    return tuple(message for name, entries in _handler_lists().items() if (message := _drain(name, entries)) is not None)


def _extension_package(config: pytest.Config) -> str:
    explicit = config.getoption("--blender-extension", default=None)
    archive_option = config.getoption("--blender-archive", default=None)
    preferences = bpy.context.preferences
    enabled = tuple(entry.module for entry in preferences.addons if entry.module.startswith("bl_ext.")) if preferences is not None else ()
    match explicit, archive_option, enabled:
        case str(package), _, _ if package:
            return package
        case _, str(archive_path), _ if archive_path:
            return f"bl_ext.user_default.{settled(read_manifest(Path(archive_path))).id}"
        case _, _, (only,):
            return only
        case _:
            pytest.fail("No Blender extension specified; pass --blender-extension or --blender-archive", pytrace=False)


# --- [COMPOSITION] ----------------------------------------------------------------------


def pytest_addoption(parser: pytest.Parser, pluginmanager: pytest.PytestPluginManager) -> None:
    """Registers Blender host test options on the pytest CLI parser."""
    if pluginmanager.is_blocked("timeout"):
        parser.addini("timeout", "Test-only deadline, inactive in benchmark mode", type="string")
    group = parser.getgroup("blender", "In-Blender host testing options")
    group.addoption("--blender-archive", action="store", default=None, help="Path to the packed Blender extension .zip archive installed for this session.")
    group.addoption("--blender-extension", action="store", default=None, help="Fully-qualified enabled extension module name (bl_ext.user_default.<id>).")
    group.addoption("--blender-artifacts", action="store", default=None, help="Directory for test artifacts and failure evidence dumps.")
    group.addoption("--blender-mode", action="store", default="headless", choices=("headless", "ui", "bench", "viewport"), help="Host execution mode active inside Blender.")
    group.addoption("--blender-gpu-backend", action="store", default=None, choices=("metal", "vulkan", "opengl"), help="GPU backend passed to Blender.")


def pytest_configure(config: pytest.Config) -> None:
    """Registers host-specific markers and verifies benchmark measurement isolation."""
    config.addinivalue_line("markers", "blender_ui: tests requiring a Blender UI window (--enable-event-simulate --no-window-focus)")
    config.addinivalue_line("markers", "blender_subprocess: tests launching an isolated Blender subprocess boundary")
    config.addinivalue_line("markers", "blender_gpu: benchmarks requiring an explicit hardware graphics backend")
    if config.getoption("--blender-mode") in {"bench", "viewport"}:
        active = tuple(name for name in ("randomly", "timeout") if config.pluginmanager.has_plugin(name))
        if active:
            raise pytest.UsageError(f"Blender benchmarks must disable measurement-distorting plugins: {active!r}")


@pytest.hookimpl(tryfirst=True)
def pytest_pycollect_makeitem(collector: pytest.Module | pytest.Class, name: str, obj: object) -> list[pytest.Function] | None:
    """Collects marked generator tests for the timer-driven host rather than pytest's synchronous call protocol."""
    if not (name.startswith("test_") and inspect.isgeneratorfunction(obj)):
        return None
    item = pytest.Function.from_parent(collector, name=name, callobj=obj)
    if item.get_closest_marker("blender_ui") is None:
        return None
    if item.get_closest_marker("parametrize") is not None:
        pytest.fail(f"Timer-driven test {item.nodeid} must declare each regime separately, not parametrize a generator", pytrace=False)
    return [item]


def pytest_collection_modifyitems(config: pytest.Config, items: list[pytest.Item]) -> None:
    """Selects background or viewport cases and excludes GPU-only cases on CPU profiles."""
    mode = config.getoption("--blender-mode")
    if mode not in {"bench", "viewport"}:
        return
    explicit_marker = bool(config.getoption("-m"))
    gpu = config.getoption("--blender-gpu-backend")
    selected = [
        item
        for item in items
        if (explicit_marker or (item.get_closest_marker("blender_ui") is not None) == (mode == "viewport")) and (gpu is not None or item.get_closest_marker("blender_gpu") is None)
    ]
    deselected = [item for item in items if item not in selected]
    items[:] = selected
    config.hook.pytest_deselected(items=deselected)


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
def identity(addon: ModuleType) -> Iterator[Identity]:
    """Holds the installed extension's actual registration scope for the session."""
    addon.unregister()
    try:
        with addon.register.__self__.opened() as registered:
            yield settled(registered)
    finally:
        addon.register()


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
    try:
        yield
    finally:
        record_pre_teardown_peak(request.node.nodeid)
        handler_leaks = _drain_leaked_handlers(baseline_handlers)
        runtime_scenes = tuple(scene.name for scene in bpy.data.scenes if scene.is_runtime_data and scene.session_uid not in baseline_runtime_scenes)
        benchmark_leaks = _datablock_leaks(baseline_datablocks, datablock_counts()) if request.config.getoption("--blender-mode") in {"bench", "viewport"} else ""
        _reset_scene()
        reset_leaks = _datablock_leaks(baseline_datablocks, datablock_counts())
        leaks = (
            *handler_leaks,
            *((f"runtime scenes leaked: {runtime_scenes!r}",) if runtime_scenes else ()),
            *((f"bpy.data datablocks leaked before reset: {benchmark_leaks}",) if benchmark_leaks else ()),
            *((f"bpy.data datablocks leaked across reset: {reset_leaks}",) if reset_leaks else ()),
        )
        if leaks:
            pytest.fail("Blender host state leaked after test:\n" + "\n".join(f"  - {item}" for item in leaks), pytrace=False)


@pytest.fixture
def scene() -> bpy.types.Scene:
    """Returns the active scene of the factory-empty Blender file."""
    active = bpy.context.scene
    assert active is not None
    return active


@pytest.fixture
def camera_scene() -> bpy.types.Scene:
    """Returns the active scene with a perspective camera and compositing enabled."""
    scene = bpy.context.scene
    assert scene is not None
    if scene.camera is None:
        camera = bpy.data.objects.new("TestCamera", bpy.data.cameras.new("TestCamera"))
        scene.collection.objects.link(camera)
        scene.camera = camera
    scene.render.use_compositing = True
    return scene


@pytest.fixture
def release_benchmark_data() -> Iterator[None]:
    """Releases deliberate benchmark allocations after per-round leak assertions."""
    before = frozenset((type(block), block.name_full) for block in bpy.data.all_ids)
    counts = datablock_counts()
    try:
        yield
    finally:
        record_pre_teardown_peak()
        owned = tuple(block for block in bpy.data.all_ids if (type(block), block.name_full) not in before)
        if owned:
            bpy.data.batch_remove(ids=owned)
        assert datablock_counts() == counts


@pytest.fixture
def render_output_dir(tmp_path: Path) -> Iterator[Path]:
    """Points Blender's render-output preference at a fresh output directory and restores it."""
    out_dir = tmp_path / "renders"
    out_dir.mkdir()
    preferences = bpy.context.preferences
    assert preferences is not None
    prior = preferences.filepaths.render_output_directory
    preferences.filepaths.render_output_directory = str(out_dir)
    try:
        yield out_dir
    finally:
        preferences.filepaths.render_output_directory = prior


@pytest.fixture
def call_op() -> CallOp:
    """Invokes a registered extension operator by identity, key, and parameters."""

    def invoke(active: Identity, key: str, params: Mapping[str, Setting | set[str] | Option[Setting]] = MappingProxyType({}), /) -> Outcome[frozenset[str]]:
        operator = getattr(getattr(bpy.ops, active.manifest.id), key)
        return called(operator, params)

    return invoke


@pytest.fixture
def eval_effect(addon: ModuleType, scene: bpy.types.Scene) -> Callable[[CompositorRecord, npt.NDArray[np.float32], Mix], npt.NDArray[np.float32]]:
    """Evaluates a single compositor effect through its scoped registration and preview service."""
    preview = PreviewScene()

    def run(record: CompositorRecord, pixels: npt.NDArray[np.float32], mix: Mix = Mix.REPLACE) -> npt.NDArray[np.float32]:
        effect = CompositorEffect(record=type(record), mix=mix)
        with Registration(addon.__name__, (preview, effect)).opened() as entered:
            active = settled(entered)
            try:
                entry = settled(effect.appended(active, scene, Entry(record=record)))
                return settled(preview.sampled(active, scene, (entry,), np.ascontiguousarray(pixels, dtype=np.float32)))
            finally:
                held = tuple(block for block, _ in preview.scene.held(active))
                if held:
                    bpy.data.batch_remove(ids=held)

    return run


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
    "CallOp",
    "PeakTelemetry",
    "PreviewSampler",
    "Registered",
    "UiPump",
    "addon",
    "assert_no_datablock_leaks",
    "blender_archive",
    "blender_artifacts",
    "call_op",
    "camera_scene",
    "clean_scene",
    "datablock_counts",
    "eval_effect",
    "identity",
    "no_datablock_leaks",
    "peak_rss_bytes",
    "peak_telemetry",
    "preview_sampler",
    "pytest_addoption",
    "pytest_collection_modifyitems",
    "pytest_configure",
    "pytest_pycollect_makeitem",
    "pytest_runtest_teardown",
    "pytest_sessionstart",
    "record_pre_teardown_peak",
    "registered",
    "release_benchmark_data",
    "render_output_dir",
    "scene",
    "ui_pump",
]
