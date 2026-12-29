"""Fixtures of every Blender session, and the cases it runs."""

from collections import Counter
from collections.abc import Callable, Collection, Generator, Iterator
from contextlib import contextmanager
import faulthandler
from functools import partial
from importlib import import_module
import os
from pathlib import Path
import shutil
import subprocess
from types import ModuleType
from typing import Protocol

import bpy
from expression.collections import Block
from expression.extra.result import catch
import gpu
import msgspec
import pytest

from rasm.blender_host.runner import extension_logs, logged_errors, RunMode, VERDICT

# --- [VALUES] ---------------------------------------------------------------------------

pytest.register_assert_rewrite(*(f"{__name__.rpartition('.')[0]}.{module}" for module in ("addons", "compositing", "pixels", "scenes")))
FAULTS = pytest.StashKey[tuple[str, ...]]()
METRICS = pytest.StashKey[dict[str, float | None]]()
_CONSOLE = pytest.StashKey[int]()

# --- [TYPES] ----------------------------------------------------------------------------


class _Limit(Protocol):
    @property
    def timeout(self) -> float: ...


class _Definition(Protocol):
    @property
    def __name__(self) -> str: ...


class Extension(msgspec.Struct, frozen=True):
    """Extension the session installed and enabled."""

    package: str

    def module(self, name: str, /) -> ModuleType:
        """Import a module of the extension by its path below the package."""
        return import_module(f"{self.package}.{name}")

    def vendored[T: _Definition](self, definition: T, /) -> T:
        """Return the copy of a library's class or function that a packed extension bundles, a different object from the installed one."""
        copy: T = getattr(self.module(definition.__module__), definition.__name__)
        return copy


class BlendFile(msgspec.Struct, frozen=True):
    """File of one case, whose scene is a new object after each `open`."""

    path: Path

    def save(self) -> None:
        """Save the current scene."""
        assert bpy.ops.wm.save_as_mainfile(filepath=str(self.path)) == {"FINISHED"}

    def open(self) -> bpy.types.Scene:
        """Open the file as it was saved."""
        assert bpy.ops.wm.open_mainfile(filepath=str(self.path)) == {"FINISHED"}
        scene = bpy.context.scene
        assert scene is not None
        return scene

    def reload(self) -> bpy.types.Scene:
        """Save the current scene and open it again."""
        self.save()
        return self.open()

    def detach(self) -> Path:
        """Save the source library and start a fresh Main database for importing it."""
        self.save()
        bpy.ops.wm.read_homefile(use_empty=True, use_factory_startup=True)
        return self.path


# --- [OPERATIONS] -----------------------------------------------------------------------


def case_mode(item: pytest.Item, /) -> RunMode:
    """Select the Blender the fixtures of a case need, including indirect requests."""
    return RunMode.UI if isinstance(item, pytest.Function) and "window" in item.fixturenames else RunMode.HEADLESS


@contextmanager
def no_datablock_leaks(*, ignore: Collection[str] = ()) -> Generator[None]:
    """Fail a case whose block leaves more datablocks of a type than it found, other than types to `ignore`, with how many of each."""
    __tracebackhide__ = True

    def held() -> Counter[str]:
        return Counter(type(block).__name__ for block in bpy.data.all_ids)

    before = held()
    try:
        yield
    finally:
        left = held() - before
    assert left.keys() <= set(ignore), ", ".join(f"{count} {kind}" for kind, count in left.items())


# --- [FIXTURES] -------------------------------------------------------------------------

# --- [FILES]


@pytest.fixture(autouse=True)
def scene(tmp_path: Path) -> Iterator[bpy.types.Scene]:  # ruff: ignore[unused-function-parameter]
    """Open an empty factory file for each case, in whose folder a failure keeps the scene, and fail one that leaves application handlers changed or in which the extension logs an error."""
    extensions = Path(bpy.utils.user_resource("EXTENSIONS"))
    logs = extension_logs(extensions)
    handlers = {name: (entries, tuple(entries)) for name in dir(bpy.app.handlers) if isinstance(entries := getattr(bpy.app.handlers, name), list)}

    def restore() -> None:
        for entries, before in handlers.values():
            entries[:] = before

    assert bpy.ops.wm.read_homefile(use_empty=True, use_factory_startup=True) == {"FINISHED"}
    restore()
    opened = bpy.context.scene
    assert opened is not None
    yield opened
    left = tuple(f"bpy.app.handlers.{name} held {before} before the case and {after} after it" for name, (entries, before) in handlers.items() if (after := tuple(entries)) != before)
    restore()
    if faults := (*left, *logged_errors(extension_logs(extensions), since=logs)):
        pytest.fail("\n".join(faults), pytrace=False)


@pytest.fixture
def camera_scene(scene: bpy.types.Scene) -> bpy.types.Scene:
    """Give the scene a camera at its origin, compositing its renders."""
    camera = bpy.data.objects.new("Camera", bpy.data.cameras.new("Camera"))
    scene.collection.objects.link(camera)
    scene.camera = camera
    scene.render.use_compositing = True
    return scene


@pytest.fixture
def blend_file(tmp_path: Path) -> BlendFile:
    """Name a file in the case's folder for its scene."""
    return BlendFile(tmp_path / "scene.blend")


@pytest.fixture
def render_output_directory(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    """Send renders to a folder of the case, through Blender's preference of the same name."""
    directory = tmp_path / "renders"
    directory.mkdir()
    preferences = bpy.context.preferences
    assert preferences is not None
    monkeypatch.setattr(preferences.filepaths, "render_output_directory", str(directory))
    return directory


# --- [EXTENSION]


@pytest.fixture(scope="session")
def extension() -> Extension:
    """Return the extension under test, the one the session's profile holds."""
    preferences = bpy.context.preferences
    assert preferences is not None
    match tuple(addon.module for addon in preferences.addons if addon.module.startswith("bl_ext.")):
        case (package,):
            return Extension(package)
        case _:
            pytest.fail("This session installed no extension. Name one with --archive", pytrace=False)


@pytest.fixture
def run_script(tmp_path: Path) -> Callable[[str], None]:
    """Run a script in another Blender, whose profile holds the extension disabled, and fail the case on an error in it."""
    resources = tmp_path / "blender"
    shutil.copytree(bpy.utils.user_resource("EXTENSIONS"), resources / "extensions")

    def run(script: str, /) -> None:
        ended = subprocess.run(
            (bpy.app.binary_path, "--offline-mode", "--factory-startup", "--background", "--python-exit-code", "1", "--python-expr", script),
            env={**os.environ, "BLENDER_USER_RESOURCES": str(resources)},
            capture_output=True,
            text=True,
        )
        assert ended.returncode == 0, ended.stdout + ended.stderr

    return run


# --- [GPU]


@pytest.fixture
def gpu_backend() -> str:
    """Start the GPU and return the backend drawing on it, as `VULKAN`."""
    gpu.init()
    return gpu.platform.backend_type_get()


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def pytest_addoption(parser: pytest.Parser) -> None:
    """Take what the launcher states about a session."""
    group = parser.getgroup("blender")
    group.addoption("--blender-artifacts", type=Path, required=True, help="Folder this session writes its results to.")
    group.addoption("--blender-gpu", action="store_true", help="Run the cases that take the GPU.")
    group.addoption("--blender-mode", type=RunMode, choices=tuple(RunMode), help="Run the cases that take a window or those that take none.")


@pytest.hookimpl(tryfirst=True)
def pytest_configure(config: pytest.Config) -> None:
    """Keep Blender's own console, which capturing hides from the watch over a case, and limit cases to 5 minutes where the suite states no limit."""
    config.stash[_CONSOLE] = os.dup(2)
    config.add_cleanup(partial(os.close, config.stash[_CONSOLE]))
    if config.pluginmanager.has_plugin("timeout") and config.option.timeout is None and not config.getini("timeout"):
        config.option.timeout = 300


def pytest_collection_modifyitems(config: pytest.Config, items: list[pytest.Item]) -> None:
    """Keep the cases that take a window where the session has one and the GPU where it may."""
    mode, gpu_allowed = config.getoption("--blender-mode"), config.getoption("--blender-gpu")

    def runs(item: pytest.Item) -> bool:
        return (mode is None or mode.windowed is case_mode(item).windowed) and (gpu_allowed or not isinstance(item, pytest.Function) or gpu_backend.name not in item.fixturenames)

    kept, removed = Block(items).partition(runs)
    config.hook.pytest_deselected(items=list(removed))
    items[:] = kept


@pytest.hookimpl(wrapper=True, optionalhook=True)
def pytest_timeout_set_timer(item: pytest.Item, settings: _Limit) -> Generator[None, object, object]:
    """End Blender with every thread's stack at twice a case's limit, as native code can keep Python from raising the limit itself."""
    faulthandler.dump_traceback_later(2 * settings.timeout, exit=True, file=item.config.stash[_CONSOLE])
    return (yield)


@pytest.hookimpl(wrapper=True, optionalhook=True)
def pytest_timeout_cancel_timer() -> Generator[None, object, object]:
    """Stop the watch as the case ends."""
    faulthandler.cancel_dump_traceback_later()
    return (yield)


@pytest.hookimpl(wrapper=True)
def pytest_runtest_makereport(item: pytest.Item) -> Generator[None, pytest.TestReport, pytest.TestReport]:
    """Save the scene of a failed case in its folder before teardown opens the next, and name the file in the report."""
    report = yield
    match report, item:
        case pytest.TestReport(when="call", outcome="failed"), pytest.Function(funcargs={"tmp_path": Path() as folder}):
            file = str(folder / "failed.blend")
            kept = catch(bpy.ops.wm.save_as_mainfile, exception=RuntimeError)(filepath=file, copy=True).map(lambda _: file).map_error(str).merge()
            report.sections.append(("Scene", kept))
            item.user_properties.append(("scene", kept))
        case _:
            pass
    return report


@pytest.hookimpl(trylast=True)
def pytest_sessionfinish(session: pytest.Session, exitstatus: int) -> None:
    """Record how the session ended."""
    config = session.config
    ending = {
        "exit_code": exitstatus,
        "faults": config.stash.get(FAULTS, ()),
        "blender_version": bpy.app.version_string,
        "blender_build_hash": bpy.app.build_hash.decode("ascii"),
        **config.stash.get(METRICS, {}),
    }
    (config.getoption("--blender-artifacts") / VERDICT).write_bytes(msgspec.json.encode(ending))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BlendFile", "Extension", "no_datablock_leaks"]
