"""Script Blender starts with, which enables the extension under test and runs pytest."""

from ast import literal_eval
from collections.abc import Callable
import ctypes
from dataclasses import dataclass
import site
import sys

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(frozen=True, slots=True, kw_only=True)
class Launch:
    """What Blender's interpreter is told before it can import anything of the environment that started it."""

    site_paths: tuple[str, ...]
    extension: str | None
    test_dependencies: bool


# --- [OPERATIONS] -----------------------------------------------------------------------


def _keep_subnormals() -> None:
    """Return the main thread to the C runtime's default floating point, as Blender flushes subnormals to zero, which numpy warns about."""
    match sys.platform:
        case "darwin":
            runtime = ctypes.CDLL(None)
            runtime.fesetenv(ctypes.byref(ctypes.c_char.in_dll(runtime, "_FE_DFL_ENV")))
        case "win32":
            save_denormals, denormal_control = 0x00000000, 0x03000000
            ctypes.CDLL("ucrtbase")["_controlfp"](save_denormals, denormal_control)
        case _:
            default_environment = ctypes.c_void_p(-1)
            ctypes.CDLL(None).fesetenv(default_environment)


def _run_from_timer(session: Callable[[], object], /) -> None:
    """Run a session in a greenlet that Blender's timer enters again after each wait for the event loop, and quit Blender once it ends."""
    import bpy
    from greenlet import greenlet

    preferences = bpy.context.preferences
    assert preferences is not None
    preferences.view.show_splash = False

    def whole() -> None:
        try:
            session()
        finally:
            bpy.ops.wm.quit_blender()

    running = greenlet(whole)

    def tick() -> float | None:
        manager = bpy.context.window_manager
        assert manager is not None
        with bpy.context.temp_override(window=manager.windows[0]):
            interval: float | None = running.switch()
        return interval

    bpy.app.timers.register(tick, persistent=True)


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def main() -> None:
    """Enable the extension, before the environment is importable unless it is to lend its packages, and run pytest."""
    import bpy

    _keep_subnormals()
    stated, *arguments = sys.argv[sys.argv.index("--") + 1 :]
    launch = Launch(**literal_eval(stated))

    def lend_environment() -> None:
        for path in launch.site_paths:
            site.addsitedir(path)

    def enable_extension() -> None:
        if launch.extension is not None and "FINISHED" not in bpy.ops.preferences.addon_enable(module=launch.extension):
            raise RuntimeError(f"Blender could not enable {launch.extension}")

    for step in (lend_environment, enable_extension) if launch.test_dependencies else (enable_extension, lend_environment):
        step()

    import pytest

    if bpy.app.background:
        if code := pytest.main(arguments):
            sys.exit(code)
    else:
        _run_from_timer(lambda: pytest.main(arguments))


if __name__ == "__main__":
    main()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
