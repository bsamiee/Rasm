"""In-Blender `--python` entrypoint: verifies host isolation, injects locked test site-packages, and drives pytest in headless or UI timer mode."""

import argparse
from collections.abc import Generator
from contextlib import ExitStack
from dataclasses import dataclass
from functools import reduce
from importlib import import_module
import inspect
import os
from pathlib import Path
import site
import sys
import time
import tomllib
from types import TracebackType
from zipfile import ZipFile

import bpy

# --- [OPERATIONS] -----------------------------------------------------------------------


def _inject_site_paths(paths: tuple[str, ...], /) -> None:
    def added(current: list[str], directory: str, /) -> list[str]:
        match directory in current:
            case True:
                return current
            case False:
                site.addsitedir(directory)
                return sys.path

    reduce(added, paths, sys.path)


# --- [COMPOSITION] ----------------------------------------------------------------------


def _require(checks: tuple[tuple[bool, str], ...], /) -> None:
    match tuple(message for refused, message in checks if refused):
        case ():
            pass
        case failures:
            raise RuntimeError("\n".join(failures))


def main() -> None:
    """Bootstraps pytest inside Blender using the arguments passed by `runner.py`."""
    started = time.perf_counter()
    after_blender = sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else []
    split = after_blender.index("--") if "--" in after_blender else len(after_blender)
    own_args, pytest_args = after_blender[:split], tuple(after_blender[split + 1 :])
    parser = argparse.ArgumentParser(prog="rasm-blender-bootstrap")
    parser.add_argument("--site-path", action="append", default=[])
    parser.add_argument("--expected-build", default=None)
    parser.add_argument("--archive", type=Path, default=None)
    parser.add_argument("--test-dependencies", action="store_true")
    parser.add_argument("--artifacts", type=Path, required=True)
    parser.add_argument("--verdict", type=Path, required=True)
    parser.add_argument("--mode", required=True)
    parser.add_argument("--measured", action="store_true")
    parser.add_argument("--gpu-backend", default=None)
    parsed = parser.parse_args(own_args)
    site_paths = tuple(str(entry) for entry in parsed.site_path)
    expected_build: str | None = parsed.expected_build
    archive: Path | None = parsed.archive
    artifacts: Path = parsed.artifacts
    verdict_path: Path = parsed.verdict
    mode: str = parsed.mode
    measured: bool = parsed.measured
    gpu_backend: str | None = parsed.gpu_backend

    build = bpy.app.build_hash.decode("ascii")
    preferences = bpy.context.preferences
    raw_resource = os.environ.get("BLENDER_USER_RESOURCES") or ""
    pre_checks = (
        (bool(expected_build) and build != expected_build, f"Blender build {build}, expected {expected_build}"),
        (bpy.app.online_access, "Blender launched with online access enabled"),
        (preferences is None, "Blender context holds no preferences"),
        (not raw_resource, "BLENDER_USER_RESOURCES is not set"),
        (measured and bool(sys.flags.hash_randomization), "Measured session hashes with a random seed, launch it with --python-use-system-env and PYTHONHASHSEED=0"),
        (measured and not sys.flags.no_user_site, "Measured session reads the user site-packages, launch it with PYTHONNOUSERSITE=1"),
    )
    _require(pre_checks)
    assert preferences is not None
    resource_root = Path(raw_resource).resolve()
    config_root = Path(bpy.utils.user_resource("CONFIG")).resolve()
    (repository,) = (repo for repo in preferences.extensions.repos if repo.module == "user_default")
    repo_dir = Path(repository.directory).resolve()
    expected_dir = resource_root / "extensions" / "user_default"
    path_checks = (
        (config_root != resource_root / "config", f"Blender config resource {config_root} does not match isolated profile {resource_root / 'config'}"),
        (repo_dir != expected_dir, f"user_default repo {repo_dir} does not match isolated profile {expected_dir}"),
    )
    _require(path_checks)

    def load_archive(archive: Path, /) -> tuple[str, dict[str, object]]:
        with ZipFile(archive) as packed:
            manifest_data = tomllib.loads(packed.read("blender_manifest.toml").decode("utf-8"))
            vendored: dict[str, str] = tomllib.loads(packed.read("vendored-imports.toml").decode("utf-8")) if "vendored-imports.toml" in packed.namelist() else {}
        extension_id = str(manifest_data["id"])
        package = f"bl_ext.{repo_dir.name}.{extension_id}"
        _inject_site_paths(site_paths if parsed.test_dependencies else ())
        match bpy.context.preferences:
            case None:
                raise RuntimeError("Blender context holds no preferences")
            case current if any(entry.module == package for entry in current.addons):
                pass
            case _:
                result = bpy.ops.preferences.addon_enable(module=package)
                _require((("FINISHED" not in result, f"Failed to enable extension {package}: {result}"),))
        installed = (repo_dir / extension_id).resolve()
        library_origins = {name: Path(import_module(f"{package}.{name}").__file__ or "").resolve() for name in vendored}
        mismatches = ((name, found, expected) for name, found in library_origins.items() if not (expected := installed / vendored[name]).is_relative_to(installed) or found != expected)
        match next(mismatches, None):
            case name, found, expected:
                raise RuntimeError(f"{package}.{name} loaded from {found}, expected {expected}")
            case None:
                pass
        _inject_site_paths(() if parsed.test_dependencies else site_paths)

        import msgspec

        from rasm.blender_host.archive import verify_installed_archive
        from rasm.testing import settled

        origins = settled(
            verify_installed_archive(archive, installed, package, library_origins=library_origins, blender_version=bpy.app.version_string, blender_build_hash=build, blender_binary=bpy.app.binary_path)
        )
        return package, msgspec.to_builtins(origins)

    match archive:
        case None:
            _inject_site_paths(site_paths)
            package, origins_dict = None, None
        case path:
            package, origins_dict = load_archive(path)

    import msgspec
    import pytest

    full_args = [
        "-p",
        "rasm_blender_host",
        *(
            (
                "-p",
                "benchmark",
                f"--benchmark-storage={artifacts}",
                "-p",
                "rasm_bench",
                "-p",
                "no:randomly",
                "-p",
                "no:timeout",
                *(("-p", "no:memray", "-p", "pytest_memray.plugin") if sys.platform != "win32" else ()),
            )
            if measured
            else ()
        ),
        *((f"--blender-archive={archive}",) if archive is not None else ()),
        *((f"--blender-extension={package}",) if package is not None else ()),
        f"--blender-artifacts={artifacts}",
        f"--blender-mode={mode}",
        *((f"--blender-gpu-backend={gpu_backend}",) if gpu_backend is not None else ()),
        *pytest_args,
    ]

    def _record_verdict(exit_code: int) -> None:
        from rasm.blender_host.plugin import peak_rss_bytes, record_pre_teardown_peak

        peak = record_pre_teardown_peak()
        match import_module("rasm.testing.bench").darwin_counters() if measured else None:
            case None:
                counters: dict[str, object] = {}
            case read:
                counters = {
                    "phys_footprint_bytes": read.lifetime_max_phys_footprint,
                    "instructions": read.instructions,
                    "pcore_ratio": read.pcycles / read.cycles if read.cycles else None,
                    "energy_nj": read.energy_nj,
                }
        verdict = {
            "exit_code": exit_code,
            "duration_seconds": time.perf_counter() - started,
            "ru_maxrss_bytes": peak_rss_bytes(),
            "undo_memory_bytes": peak.undo_memory_bytes,
            "datablock_counts": dict(peak.datablock_counts),
            **counters,
            "blender_version": bpy.app.version_string,
            "blender_build_hash": build,
            "origins": origins_dict,
        }
        verdict_path.write_bytes(msgspec.json.format(msgspec.json.encode(verdict), indent=2) + b"\n")

    def drive_ui_session() -> None:
        from _pytest.config import get_config

        @dataclass(frozen=True, slots=True)
        class UiReady:
            """Idle cursor positioned at `index` within the collected test items."""

            index: int = 0

        @dataclass(frozen=True, slots=True)
        class UiActive:
            """Running generator test item stepped across Blender timer callbacks."""

            index: int
            active: Generator[float]
            item: pytest.Function
            started: float

        type UiPhase = UiReady | UiActive

        match bpy.context.preferences:
            case None:
                pass
            case preferences:
                preferences.view.show_splash = False

        config = get_config(full_args)
        config.parse(full_args)
        session = pytest.Session.from_config(config)
        phase: UiPhase | None = None

        def _window() -> bpy.types.Window:
            match bpy.context.window_manager:
                case manager if manager is not None and manager.windows:
                    return manager.windows[0]
                case _:
                    raise RuntimeError("Blender UI window closed before pytest completed")

        def _next_item(index: int) -> pytest.Item | None:
            return session.items[index + 1] if index + 1 < len(session.items) else None

        def _reported(item: pytest.Item, call: pytest.CallInfo[object]) -> pytest.TestReport:
            match item.ihook.pytest_runtest_makereport(item=item, call=call):
                case pytest.TestReport() as report:
                    item.ihook.pytest_runtest_logreport(report=report)
                    return report
                case report:
                    raise TypeError(f"Expected pytest.TestReport, got {type(report).__name__}")

        def _teardown(item: pytest.Item, index: int) -> None:
            _reported(item, pytest.CallInfo.from_call(lambda: item.ihook.pytest_runtest_teardown(item=item, nextitem=_next_item(index)), when="teardown"))
            item.ihook.pytest_runtest_logfinish(nodeid=item.nodeid, location=item.location)

        def _finish_generator(phase: UiActive, excinfo: pytest.ExceptionInfo[BaseException] | None) -> None:
            stop = time.perf_counter()
            _reported(phase.item, pytest.CallInfo(result=None, excinfo=excinfo, start=phase.started, stop=stop, duration=stop - phase.started, when="call", _ispytest=True))
            _teardown(phase.item, phase.index)

        def _finalize(code: int) -> None:
            def finish() -> None:
                _record_verdict(code)
                bpy.ops.wm.quit_blender()

            with ExitStack() as cleanup:
                cleanup.callback(finish)
                config.hook.pytest_sessionfinish(session=session, exitstatus=code)
                config._ensure_unconfigure()

        def _start_item(index: int) -> UiPhase:
            current = session.items[index]
            match current:
                case pytest.Function() if inspect.isgeneratorfunction(current.obj):
                    current.ihook.pytest_runtest_logstart(nodeid=current.nodeid, location=current.location)
                    setup = _reported(current, pytest.CallInfo.from_call(lambda: current.ihook.pytest_runtest_setup(item=current), when="setup"))
                    match setup.passed:
                        case True:
                            params = inspect.signature(current.obj).parameters
                            funcargs = {name: current.funcargs[name] for name in params if name in current.funcargs}
                            return UiActive(index=index, active=current.obj(**funcargs), item=current, started=time.perf_counter())
                        case False:
                            _teardown(current, index)
                case _ if measured:
                    raise RuntimeError(f"Viewport benchmark {current.nodeid} must be a blender_ui generator yielding to Blender's event loop")
                case _:
                    current.ihook.pytest_runtest_protocol(item=current, nextitem=_next_item(index))
            return UiReady(index=index + 1)

        def _advance(active: UiActive, /) -> tuple[UiPhase, float]:
            step_call = pytest.CallInfo.from_call(lambda: next(active.active), when="call")
            match step_call.excinfo:
                case None:
                    delay = step_call.result
                    return active, delay if isinstance(delay, int | float) and delay >= 0 else 0.0
                case error:
                    _finish_generator(active, None if error.errisinstance(StopIteration) else error)
                    return UiReady(index=active.index + 1), 0.0

        def _failed(_kind: type[BaseException] | None, error: BaseException | None, _traceback: TracebackType | None) -> None:
            match error:
                case None:
                    pass
                case _:
                    _finalize(pytest.ExitCode.INTERNAL_ERROR)

        def _step() -> float | None:
            nonlocal phase
            with ExitStack() as cleanup:
                cleanup.push(_failed)
                match phase:
                    case None:
                        config._do_configure()
                        config.hook.pytest_sessionstart(session=session)
                        config.hook.pytest_collection(session=session)
                        phase = UiReady()
                        match session.testsfailed:
                            case 0:
                                pass
                            case failed:
                                session.shouldfail = f"{failed} errors during collection"
                        return 0.0
                    case UiActive() as active:
                        with bpy.context.temp_override(window=_window()):
                            phase, delay = _advance(active)
                            return delay
                    case UiReady(index=index) if index >= len(session.items) or session.shouldfail or session.shouldstop:
                        code = pytest.ExitCode.TESTS_FAILED if session.testsfailed else (pytest.ExitCode.NO_TESTS_COLLECTED if session.testscollected == 0 else pytest.ExitCode.OK)
                    case UiReady(index=index):
                        with bpy.context.temp_override(window=_window()):
                            phase = _start_item(index)
                        return 0.0
            _finalize(int(code))
            return None

        bpy.app.timers.register(_step, first_interval=0.0, persistent=True)

    match bpy.app.background:
        case True:
            code = int(pytest.main(full_args))
            _record_verdict(code)
            match code:
                case 0:
                    return
                case _:
                    sys.exit(code)
        case False:
            drive_ui_session()


if __name__ == "__main__":
    main()
