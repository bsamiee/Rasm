"""In-Blender `--python` entrypoint: verifies host isolation, injects locked test site-packages, and drives pytest in headless or UI timer mode."""

import argparse
from collections import Counter
from collections.abc import Callable, Generator
import ctypes
from dataclasses import dataclass, field
import inspect
import os
from pathlib import Path
import site
import sys
import time
import tomllib
from zipfile import ZipFile

import bpy

# --- [CONSTANTS] ------------------------------------------------------------------------

_RUSAGE_INFO_V6 = 6

# --- [MODELS] ---------------------------------------------------------------------------


class _RusageInfoV6(ctypes.Structure):
    """macOS `struct rusage_info_v6` layout for unprivileged `proc_pid_rusage` telemetry."""

    _fields_ = (
        ("ri_uuid", ctypes.c_uint8 * 16),
        ("ri_user_time", ctypes.c_uint64),
        ("ri_system_time", ctypes.c_uint64),
        ("ri_pkg_idle_wkups", ctypes.c_uint64),
        ("ri_interrupt_wkups", ctypes.c_uint64),
        ("ri_pageins", ctypes.c_uint64),
        ("ri_wired_size", ctypes.c_uint64),
        ("ri_resident_size", ctypes.c_uint64),
        ("ri_phys_footprint", ctypes.c_uint64),
        ("ri_proc_start_abstime", ctypes.c_uint64),
        ("ri_proc_exit_abstime", ctypes.c_uint64),
        ("ri_child_user_time", ctypes.c_uint64),
        ("ri_child_system_time", ctypes.c_uint64),
        ("ri_child_pkg_idle_wkups", ctypes.c_uint64),
        ("ri_child_interrupt_wkups", ctypes.c_uint64),
        ("ri_child_pageins", ctypes.c_uint64),
        ("ri_child_elapsed_abstime", ctypes.c_uint64),
        ("ri_diskio_bytesread", ctypes.c_uint64),
        ("ri_diskio_byteswritten", ctypes.c_uint64),
        ("ri_cpu_time_qos_default", ctypes.c_uint64),
        ("ri_cpu_time_qos_maintenance", ctypes.c_uint64),
        ("ri_cpu_time_qos_background", ctypes.c_uint64),
        ("ri_cpu_time_qos_utility", ctypes.c_uint64),
        ("ri_cpu_time_qos_legacy", ctypes.c_uint64),
        ("ri_cpu_time_qos_user_initiated", ctypes.c_uint64),
        ("ri_cpu_time_qos_user_interactive", ctypes.c_uint64),
        ("ri_billed_system_time", ctypes.c_uint64),
        ("ri_serviced_system_time", ctypes.c_uint64),
        ("ri_logical_writes", ctypes.c_uint64),
        ("ri_lifetime_max_phys_footprint", ctypes.c_uint64),
        ("ri_instructions", ctypes.c_uint64),
        ("ri_cycles", ctypes.c_uint64),
        ("ri_billed_energy", ctypes.c_uint64),
        ("ri_serviced_energy", ctypes.c_uint64),
        ("ri_interval_max_phys_footprint", ctypes.c_uint64),
        ("ri_runnable_time", ctypes.c_uint64),
        ("ri_flags", ctypes.c_uint64),
        ("ri_user_ptime", ctypes.c_uint64),
        ("ri_system_ptime", ctypes.c_uint64),
        ("ri_pinstructions", ctypes.c_uint64),
        ("ri_pcycles", ctypes.c_uint64),
        ("ri_energy_nj", ctypes.c_uint64),
        ("ri_penergy_nj", ctypes.c_uint64),
        ("ri_secure_time_in_system", ctypes.c_uint64),
        ("ri_secure_ptime_in_system", ctypes.c_uint64),
        ("ri_neural_footprint", ctypes.c_uint64),
        ("ri_lifetime_max_neural_footprint", ctypes.c_uint64),
        ("ri_interval_max_neural_footprint", ctypes.c_uint64),
        ("ri_conclave_footprint", ctypes.c_uint64),
        ("ri_page_wait_time_mach", ctypes.c_uint64),
        ("ri_page_cache_hits", ctypes.c_uint64),
        ("ri_reserved", ctypes.c_uint64 * 6),
    )


@dataclass(frozen=True, slots=True)
class _DarwinCounters:
    """Snapshot of Darwin `RUSAGE_INFO_V6` hardware counters for this process."""

    lifetime_max_phys_footprint: int
    instructions: int
    pinstructions: int
    energy_nj: int


@dataclass(slots=True)
class _UiState:
    """Mutable cursor stepping one pytest session across Blender main-loop timer passes."""

    started: bool = False
    index: int = 0
    items: list[object] = field(default_factory=list)
    active: Generator[float] | None = None
    active_item: object | None = None
    active_start: float = 0.0


# --- [OPERATIONS] -----------------------------------------------------------------------


def _darwin_counters() -> _DarwinCounters | None:
    if sys.platform != "darwin":
        return None
    lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
    info = _RusageInfoV6()
    if lib.proc_pid_rusage(os.getpid(), _RUSAGE_INFO_V6, ctypes.byref(info)) != 0:
        return None
    return _DarwinCounters(
        lifetime_max_phys_footprint=int(info.ri_lifetime_max_phys_footprint), instructions=int(info.ri_instructions), pinstructions=int(info.ri_pinstructions), energy_nj=int(info.ri_energy_nj)
    )


def _inject_site_paths(paths: tuple[str, ...], /) -> None:
    for entry in paths:
        if entry not in sys.path:
            site.addsitedir(entry)


def _enable_extension(package: str, /) -> None:
    preferences = bpy.context.preferences
    if preferences is None:
        raise RuntimeError("Blender context holds no preferences")
    enabled = {entry.module for entry in preferences.addons}
    if package not in enabled:
        result = bpy.ops.preferences.addon_enable(module=package)
        if "FINISHED" not in result:
            raise RuntimeError(f"Failed to enable extension {package}: {result}")


def _verify_host(expected_build: str | None, /) -> tuple[str, Path]:
    build = bpy.app.build_hash.decode("ascii")
    if bool(expected_build) and build != expected_build:
        raise RuntimeError(f"Blender build {build}, expected {expected_build}")
    if bpy.app.online_access:
        raise RuntimeError("Blender launched with online access enabled")
    preferences = bpy.context.preferences
    if preferences is None:
        raise RuntimeError("Blender context holds no preferences")
    match os.environ.get("BLENDER_USER_RESOURCES"):
        case str(raw_resource) if raw_resource:
            resource_root = Path(raw_resource).resolve()
        case _:
            raise RuntimeError("BLENDER_USER_RESOURCES is not set")
    config_root = Path(bpy.utils.user_resource("CONFIG")).resolve()
    if config_root != resource_root / "config":
        raise RuntimeError(f"Blender config resource {config_root} does not match isolated profile {resource_root / 'config'}")
    (repository,) = (repo for repo in preferences.extensions.repos if repo.module == "user_default")
    directory = Path(repository.directory).resolve()
    expected_dir = resource_root / "extensions" / "user_default"
    if directory != expected_dir:
        raise RuntimeError(f"user_default repo {directory} does not match isolated profile {expected_dir}")
    return build, directory


def _build_pytest_args(pytest_args: tuple[str, ...], *, archive: Path | None, package: str | None, artifacts: Path, mode: str, gpu_backend: str | None) -> list[str]:
    prefix: list[str] = ["-p", "rasm_blender_testing.plugin"]
    if mode in {"bench", "viewport"}:
        prefix.extend(("-p", "benchmark", "-p", "no:randomly", "-p", "no:timeout"))
    if archive is not None:
        prefix.append(f"--blender-archive={archive}")
    if package is not None:
        prefix.append(f"--blender-extension={package}")
    prefix.append(f"--blender-artifacts={artifacts}")
    prefix.append(f"--blender-mode={mode}")
    if gpu_backend is not None:
        prefix.append(f"--blender-gpu-backend={gpu_backend}")
    return [*prefix, *pytest_args]


def _parse_argv(raw: list[str], /) -> tuple[argparse.Namespace, tuple[str, ...]]:
    after_blender = raw[raw.index("--") + 1 :] if "--" in raw else []
    if "--" in after_blender:
        split = after_blender.index("--")
        own_args, pytest_args = after_blender[:split], tuple(after_blender[split + 1 :])
    else:
        own_args, pytest_args = after_blender, ()
    parser = argparse.ArgumentParser(prog="rasm-blender-bootstrap")
    parser.add_argument("--site-path", action="append", default=[])
    parser.add_argument("--expected-build", default=None)
    parser.add_argument("--archive", type=Path, default=None)
    parser.add_argument("--artifacts", type=Path, required=True)
    parser.add_argument("--verdict", type=Path, required=True)
    parser.add_argument("--mode", required=True)
    parser.add_argument("--gpu-backend", default=None)
    return parser.parse_args(own_args), pytest_args


def _drive_ui_session(pytest_args: list[str], on_complete: Callable[[int], None], /) -> None:
    import pytest

    preferences = bpy.context.preferences
    if preferences is not None:
        preferences.view.show_splash = False

    config = pytest.Config.fromdictargs({}, pytest_args)
    session = pytest.Session.from_config(config)
    state = _UiState()

    def _window() -> bpy.types.Window:
        manager = bpy.context.window_manager
        if manager is None or not manager.windows:
            raise RuntimeError("Blender UI window closed before pytest completed")
        return manager.windows[0]

    def _finish_generator(item: pytest.Item, nextitem: pytest.Item | None, start: float, excinfo: pytest.ExceptionInfo[BaseException] | None) -> None:
        stop = time.perf_counter()
        call = pytest.CallInfo(result=None, excinfo=excinfo, start=start, stop=stop, duration=stop - start, when="call", _ispytest=True)
        report = item.ihook.pytest_runtest_makereport(item=item, call=call)
        item.ihook.pytest_runtest_logreport(report=report)
        if report.failed:
            session.testsfailed += 1
        teardown = pytest.CallInfo.from_call(lambda: item.ihook.pytest_runtest_teardown(item=item, nextitem=nextitem), when="teardown")
        teardown_rep = item.ihook.pytest_runtest_makereport(item=item, call=teardown)
        item.ihook.pytest_runtest_logreport(report=teardown_rep)
        if teardown_rep.failed:
            session.testsfailed += 1
        item.ihook.pytest_runtest_logfinish(nodeid=item.nodeid, location=item.location)

    def _finalize(code: int) -> None:
        try:
            config.hook.pytest_sessionfinish(session=session, exitstatus=code)
            config._ensure_unconfigure()
        finally:
            on_complete(code)
            bpy.ops.wm.quit_blender()

    def _advance_active(active: Generator[float], item: pytest.Item, nextitem: pytest.Item | None) -> float:
        with bpy.context.temp_override(window=_window()):
            step_call = pytest.CallInfo.from_call(lambda: next(active), when="call")
        if step_call.excinfo is None:
            delay = step_call.result
            return float(delay) if isinstance(delay, int | float) and delay >= 0 else 0.0
        excinfo = None if step_call.excinfo.errisinstance(StopIteration) else step_call.excinfo
        _finish_generator(item, nextitem, state.active_start, excinfo)
        state.active, state.active_item, state.index = None, None, state.index + 1
        return 0.0

    def _step() -> float | None:
        completed = False
        try:
            if not state.started:
                state.started = True
                config._do_configure()
                config.hook.pytest_sessionstart(session=session)
                config.hook.pytest_collection(session=session)
                state.items = list(session.items)
                completed = True
                return 0.0

            if state.active is not None and isinstance(state.active_item, pytest.Item):
                nextitem = state.items[state.index + 1] if state.index + 1 < len(state.items) else None
                delay = _advance_active(state.active, state.active_item, nextitem if isinstance(nextitem, pytest.Item) else None)
                completed = True
                return delay

            if state.index >= len(state.items):
                exit_code = int(pytest.ExitCode.TESTS_FAILED) if session.testsfailed else (int(pytest.ExitCode.NO_TESTS_COLLECTED) if session.testscollected == 0 else int(pytest.ExitCode.OK))
                _finalize(exit_code)
                completed = True
                return None

            current = state.items[state.index]
            next_raw = state.items[state.index + 1] if state.index + 1 < len(state.items) else None
            nextitem = next_raw if isinstance(next_raw, pytest.Item) else None
            if isinstance(current, pytest.Function) and inspect.isgeneratorfunction(current.obj):
                current.ihook.pytest_runtest_logstart(nodeid=current.nodeid, location=current.location)
                setup = pytest.CallInfo.from_call(lambda: current.ihook.pytest_runtest_setup(item=current), when="setup")
                setup_rep = current.ihook.pytest_runtest_makereport(item=current, call=setup)
                current.ihook.pytest_runtest_logreport(report=setup_rep)
                if not setup_rep.passed:
                    if setup_rep.failed:
                        session.testsfailed += 1
                    teardown = pytest.CallInfo.from_call(lambda: current.ihook.pytest_runtest_teardown(item=current, nextitem=nextitem), when="teardown")
                    teardown_rep = current.ihook.pytest_runtest_makereport(item=current, call=teardown)
                    current.ihook.pytest_runtest_logreport(report=teardown_rep)
                    current.ihook.pytest_runtest_logfinish(nodeid=current.nodeid, location=current.location)
                    state.index += 1
                    completed = True
                    return 0.0
                params = inspect.signature(current.obj).parameters
                funcargs = {name: current.funcargs[name] for name in params if name in current.funcargs}
                state.active = current.obj(**funcargs)
                state.active_item = current
                state.active_start = time.perf_counter()
                completed = True
                return 0.0

            if isinstance(current, pytest.Item):
                with bpy.context.temp_override(window=_window()):
                    current.ihook.pytest_runtest_protocol(item=current, nextitem=nextitem)
            state.index += 1
            completed = True
            return 0.0
        finally:
            if not completed:
                _finalize(int(pytest.ExitCode.INTERNAL_ERROR))

    bpy.app.timers.register(_step, first_interval=0.0, persistent=True)


# --- [COMPOSITION] ----------------------------------------------------------------------


def main() -> None:
    """Bootstraps pytest inside Blender using the arguments passed by `runner.py`."""
    started = time.perf_counter()
    parsed, pytest_args = _parse_argv(sys.argv)
    site_paths = tuple(str(entry) for entry in parsed.site_path)
    expected_build: str | None = parsed.expected_build
    archive: Path | None = parsed.archive
    artifacts: Path = parsed.artifacts
    verdict_path: Path = parsed.verdict
    mode: str = parsed.mode
    gpu_backend: str | None = parsed.gpu_backend

    build, repo_dir = _verify_host(expected_build)
    package: str | None = None
    origins_dict: dict[str, object] | None = None

    if archive is not None:
        with ZipFile(archive) as packed:
            names = frozenset(packed.namelist())
            manifest_data = tomllib.loads(packed.read("blender_manifest.toml").decode("utf-8"))
        extension_id = str(manifest_data["id"])
        package = f"bl_ext.{repo_dir.name}.{extension_id}"
        if "rasm_extension/__init__.py" in names:
            _enable_extension(package)
            _inject_site_paths(site_paths)
        else:
            _inject_site_paths(site_paths)
            _enable_extension(package)

        import msgspec

        from rasm_blender_testing.archive import verify_installed_archive
        from rasm_testing import settled

        origins = settled(verify_installed_archive(archive, repo_dir / extension_id, package, blender_version=bpy.app.version_string, blender_build_hash=build, blender_binary=bpy.app.binary_path))
        origins_dict = msgspec.to_builtins(origins)
    else:
        _inject_site_paths(site_paths)

    import msgspec
    import pytest

    from rasm_blender_testing.plugin import peak_rss_bytes, peak_telemetry

    full_args = _build_pytest_args(pytest_args, archive=archive, package=package, artifacts=artifacts, mode=mode, gpu_backend=gpu_backend)

    def _record_verdict(exit_code: int) -> None:
        pre_teardown = peak_telemetry()
        counters = _darwin_counters()
        live_datablocks = dict(Counter(type(block).__name__ for block in bpy.data.all_ids))
        ru_maxrss_bytes = max(pre_teardown.ru_maxrss_bytes, peak_rss_bytes())
        undo_memory_bytes = max(pre_teardown.undo_memory_bytes, int(bpy.app.memory_usage_undo()))
        datablock_counts = dict(pre_teardown.datablock_counts) if sum(pre_teardown.datablock_counts.values()) >= sum(live_datablocks.values()) else live_datablocks
        phys_candidates = tuple(value for value in (pre_teardown.phys_footprint_bytes, None if counters is None else counters.lifetime_max_phys_footprint) if value is not None)
        pcore_ratio = None if counters is None or counters.instructions == 0 else counters.pinstructions / counters.instructions
        verdict = {
            "exit_code": exit_code,
            "duration_seconds": time.perf_counter() - started,
            "ru_maxrss_bytes": ru_maxrss_bytes,
            "undo_memory_bytes": undo_memory_bytes,
            "datablock_counts": datablock_counts,
            "phys_footprint_bytes": max(phys_candidates) if phys_candidates else None,
            "instructions": None if counters is None else counters.instructions,
            "pcore_ratio": pcore_ratio,
            "energy_nj": None if counters is None else counters.energy_nj,
            "blender_version": bpy.app.version_string,
            "blender_build_hash": build,
            "origins": origins_dict,
        }
        verdict_path.write_bytes(msgspec.json.format(msgspec.json.encode(verdict), indent=2) + b"\n")

    if bpy.app.background:
        code = int(pytest.main(full_args))
        _record_verdict(code)
        if code != 0:
            sys.exit(code)
        return

    _drive_ui_session(full_args, _record_verdict)


if __name__ == "__main__":
    main()
