"""Pytest plugin loaded inside Blender: extension fixtures, scene isolation, datablock leak detection, and UI event pumping."""

from collections import Counter
from collections.abc import Callable, Collection, Generator, Iterator, Mapping
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass, field
from importlib import import_module
import inspect
from itertools import repeat
from pathlib import Path
import re
import sys
from tempfile import mkdtemp
from time import monotonic
from types import MappingProxyType, ModuleType
from typing import Literal, Protocol

import bpy
from expression import Option
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray
import psutil
import pytest

from rasm.blender.commands.operators import called, Setting
from rasm.blender.data import Declarations, Identity, Ownership, Registration, Snapshot
from rasm.blender.render import CameraPose, CompositorEffect, CompositorRecord, Entry, Mix, PreviewScene
from rasm.blender_host.archive import read_manifest
from rasm.blender_host.bench.cycles_log import CyclesMetrics, parse_cycles_log
from rasm.blender_host.bootstrap import collect_ui_cases
from rasm.blender_host.runner import GpuBackend, RunMode
from rasm.records import Outcome
from rasm.testing import settled

if sys.platform != "win32":
    import resource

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

# --- [MODELS] ---------------------------------------------------------------------------


class PeakTelemetry(msgspec.Struct, frozen=True, kw_only=True):
    """High-water undo memory and `bpy.data` ID census captured before scene teardown, the lifetime peaks `ru_maxrss` and `phys_footprint` keep needing no sampling."""

    undo_memory_bytes: int = 0
    datablock_counts: Mapping[str, int] = MappingProxyType({})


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
        yield from repeat(interval, count)

    @staticmethod
    def until(ready: Callable[[], bool], /, *, timeout: float = 5.0, interval: float = 0.0, describe: Callable[[], object] | None = None) -> Generator[float]:
        """Pumps Blender's main loop until `ready()` returns true or `timeout` seconds elapse."""
        deadline = monotonic() + timeout

        def waiting() -> bool:
            match ready():
                case True:
                    return False
                case False if monotonic() >= deadline:
                    state = "" if describe is None else f": {describe()!r}"
                    pytest.fail(f"UI condition timed out after {timeout:.2f}s{state}", pytrace=False)
                case False:
                    return True

        yield from (interval for _ in iter(waiting, False))

    def area(self, space_type: str = "VIEW_3D", /) -> tuple[bpy.types.Area, bpy.types.Region]:
        """Returns the first area matching `space_type` and its `WINDOW` region on the active window."""
        screen = self.window.screen
        match next((candidate for candidate in screen.areas if candidate.type == space_type), None):
            case None:
                pytest.fail(f"Active screen holds no {space_type} area", pytrace=False)
            case area:
                match next((candidate for candidate in area.regions if candidate.type == "WINDOW"), None):
                    case None:
                        pytest.fail(f"{space_type} area holds no WINDOW region", pytrace=False)
                    case region:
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

    def _render_stack(self, entries: tuple[bpy.types.SceneCompositorEffect, ...], plane: NDArray[numpy.float32], viewpoint: CameraPose | bpy.types.Object | None, /) -> NDArray[numpy.float32]:
        match viewpoint:
            case None:
                return settled(self.preview.sampled(self.identity, self.scene, entries, plane))
            case _:
                render = self.render_module
                lighting = render.PreviewLighting()
                world, _ = settled(lighting.prepared())
                routed = tuple(render.RoutedEntry(entry=entry, group=group) for entry in entries if (group := entry.node_group) is not None)
                staging = render.Staging(source=self.scene, input=plane, world=world, sun=lighting.sun, stack=render.PreviewStack(routed=routed), viewpoint=viewpoint)
                return settled(self.preview.rendered(self.identity, staging)).plane[..., : plane.shape[2]]

    def __call__(
        self, entries: tuple[bpy.types.SceneCompositorEffect, ...], plane: NDArray[numpy.float32], /, *, alpha: bool = False, viewpoint: CameraPose | bpy.types.Object | None = None
    ) -> NDArray[numpy.float32]:
        """Samples compositor entries, reading alpha through an opaque RGB probe on request."""
        contiguous = numpy.ascontiguousarray(plane, dtype=numpy.float32)
        match contiguous.shape, alpha:
            case (height, width, 4), True if height and width:
                result = self._render_stack(entries, contiguous, viewpoint)
                with ExitStack() as cleanup:
                    probe = _alpha_probe(cleanup, self.scene)
                    alpha_plane = self._render_stack((*entries, probe), contiguous, viewpoint)
                return numpy.concatenate((result[..., :3], alpha_plane[..., :1]), axis=-1)
            case (height, width, channels), _ if height and width and 1 <= channels <= 4:
                return self._render_stack(entries, contiguous, viewpoint)
            case _:
                raise ValueError(f"Preview plane needs a positive height and width and up to four channels, received {contiguous.shape}")


# --- [OPERATIONS] -----------------------------------------------------------------------


def _alpha_probe(scope: ExitStack, scene: bpy.types.Scene, /) -> bpy.types.SceneCompositorEffect:
    tree = bpy.data.node_groups.new("Alpha Probe", "CompositorNodeTree")
    assert tree is not None
    scope.callback(bpy.data.node_groups.remove, tree)

    def colored(direction: Literal["INPUT", "OUTPUT"], /) -> None:
        socket = tree.interface.new_socket(name="Image", in_out=direction)
        settled(Snapshot.of(type(socket), {("socket_type",): bpy.types.NodeSocketColor.__name__}).apply(socket).outcome)

    seq.iter(colored)(("INPUT", "OUTPUT"))
    source = tree.nodes.new(bpy.types.NodeGroupInput.__name__)
    separate = tree.nodes.new(bpy.types.CompositorNodeSeparateColor.__name__)
    combine = tree.nodes.new(bpy.types.CompositorNodeCombineColor.__name__)
    target = tree.nodes.new(bpy.types.NodeGroupOutput.__name__)
    opacity = separate.outputs["Alpha"]
    tree.links.new(source.outputs["Image"], separate.inputs["Image"])
    for channel in ("Red", "Green", "Blue"):
        tree.links.new(opacity, combine.inputs[channel])
    tree.links.new(combine.outputs["Image"], target.inputs["Image"])

    entry = scene.compositor_effects.new(tree.name)
    scope.callback(scene.compositor_effects.remove, entry)
    entry.node_group = tree
    return entry


def peak_rss_bytes() -> int:
    """Returns the process's lifetime peak resident bytes: `ru_maxrss`, which counts bytes on Darwin and KiB on Linux, and the peak working set on Windows."""
    match psutil.Process().memory_info() if sys.platform == "win32" else resource:
        case object(peak_wset=int(peak)):
            return peak
        case object(getrusage=usage, RUSAGE_SELF=process):
            return int(usage(process).ru_maxrss) * (1 if sys.platform == "darwin" else 1024)
        case _:
            raise NotImplementedError(sys.platform)


def record_pre_teardown_peak() -> PeakTelemetry:
    """Keeps the session's highest `bpy.app.memory_usage_undo()` and largest live `bpy.data` ID census, sampled before teardown resets the scene."""
    counts, prior = datablock_counts(), _PEAK.snapshot
    _PEAK.snapshot = PeakTelemetry(
        undo_memory_bytes=max(bpy.app.memory_usage_undo(), prior.undo_memory_bytes), datablock_counts=counts if sum(counts.values()) >= sum(prior.datablock_counts.values()) else prior.datablock_counts
    )
    return _PEAK.snapshot


def _handler_lists() -> Mapping[str, list[object]]:
    return {name: value for name in dir(bpy.app.handlers) if not name.startswith("_") and isinstance(value := getattr(bpy.app.handlers, name), list)}


def _handler_changes(name: str, before: tuple[int, ...], after: tuple[int, ...], /) -> str:
    original, current = Counter(before), Counter(after)
    added, removed = (sum(delta.values()) for delta in (current - original, original - current))
    return f"handlers.{name}: +{added} leaked, -{removed} removed" if added or removed else f"handlers.{name}: reordered"


def datablock_counts() -> Mapping[str, int]:
    """Counts live datablocks in `bpy.data.all_ids` grouped by concrete RNA type name."""
    return MappingProxyType(Counter(type(block).__name__ for block in bpy.data.all_ids))


def _datablock_leaks(before: Mapping[str, int], after: Mapping[str, int], /, *, ignore: Collection[str] = ()) -> str:
    return ", ".join(f"{kind}=+{delta}" for kind in sorted(after) if kind not in ignore if (delta := after[kind] - before.get(kind, 0)) > 0)


def assert_no_datablock_leaks(before: Mapping[str, int], after: Mapping[str, int], /, *, label: str = "bpy.data", ignore: Collection[str] = ()) -> None:
    """Fails immediately if `after` holds more non-excluded datablocks of any RNA kind than `before`."""
    match _datablock_leaks(before, after, ignore=ignore):
        case "":
            pass
        case summary:
            pytest.fail(f"{label}: leaked bpy.data datablocks: {summary}", pytrace=False)


@contextmanager
def no_datablock_leaks(*, label: str = "bpy.data", ignore: Collection[str] = ()) -> Generator[None]:
    """Reports net new Blender IDs and preserves body exceptions when the scope fails."""
    before = datablock_counts()
    try:
        yield
    except BaseException as failure:
        match _datablock_leaks(before, datablock_counts(), ignore=ignore):
            case "":
                pass
            case summary:
                failure.add_note(f"{label}: leaked bpy.data datablocks: {summary}")
        raise
    else:
        assert_no_datablock_leaks(before, datablock_counts(), label=label, ignore=ignore)


@contextmanager
def preview_sampler(identity: Identity, scene: bpy.types.Scene, /, *, render_module: ModuleType | None = None, preview: PreviewScene | None = None) -> Generator[PreviewSampler]:
    """Samples through the supplied or a fresh preview service and releases its newly owned runtime data."""
    render = import_module("rasm.blender.render") if render_module is None else render_module
    service: PreviewScene = render.PreviewScene() if preview is None else preview
    owners = tuple(row for row in service.acquisitions(identity) if isinstance(row, Ownership))

    def held() -> dict[int, bpy.types.ID]:
        return {block.session_uid: block for owner in owners for block, _ in owner.held(identity) if block.is_runtime_data}

    baseline = frozenset(held())

    def release() -> None:
        if created := tuple(block for uid, block in held().items() if uid not in baseline):
            bpy.data.batch_remove(ids=created)

    with ExitStack() as cleanup:
        cleanup.callback(release)
        cleanup.callback(record_pre_teardown_peak)
        yield PreviewSampler(identity=identity, scene=scene, preview=service, render_module=render)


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
    _PEAK.snapshot = PeakTelemetry()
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
def sampler(identity: Identity, camera_scene: bpy.types.Scene, render: ModuleType) -> Iterator[PreviewSampler]:
    """Yields a compositor sampler for the camera scene and releases its preview runtime data after the case."""
    with preview_sampler(identity, camera_scene, render_module=render) as active:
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
        reset_leaks = _datablock_leaks(baseline_datablocks, datablock_counts())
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
def eval_effect(addon: ModuleType, scene: bpy.types.Scene) -> Callable[[CompositorRecord, NDArray[numpy.float32], Mix], NDArray[numpy.float32]]:
    """Evaluates a single compositor effect through its scoped registration and preview service."""
    preview = PreviewScene()

    def run(record: CompositorRecord, pixels: NDArray[numpy.float32], mix: Mix = Mix.REPLACE) -> NDArray[numpy.float32]:
        effect = CompositorEffect(record=type(record), mix=mix)
        with Registration(addon.__name__, (preview, effect)).opened() as entered, ExitStack() as scope:
            active = settled(entered)
            sample = scope.enter_context(preview_sampler(active, scene, preview=preview))
            entry = settled(effect.appended(active, scene, Entry(record=record)))
            scope.callback(scene.compositor_effects.remove, entry)
            return sample((entry,), pixels)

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
    "installed",
    "no_datablock_leaks",
    "peak_rss_bytes",
    "preview_sampler",
    "pytest_addoption",
    "pytest_collection_modifyitems",
    "pytest_configure",
    "pytest_pycollect_makeitem",
    "pytest_runtest_makereport",
    "pytest_runtest_teardown",
    "pytest_sessionfinish",
    "pytest_sessionstart",
    "record_pre_teardown_peak",
    "registered",
    "render",
    "render_output_dir",
    "sampler",
    "scene",
    "ui_pump",
]
