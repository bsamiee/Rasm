"""Run pytest inside Blender with isolated resources and recorded session evidence."""

import argparse
from collections.abc import Callable, Generator
from contextlib import AbstractContextManager, closing, nullcontext
from functools import partial
from importlib import import_module
import inspect
from math import isfinite
import os
from pathlib import Path
import site
import sys
from tempfile import NamedTemporaryFile
import time
import tomllib
from traceback import format_exception, print_exc, print_exception
from zipfile import ZipFile


def _inject_site_paths(paths: tuple[str, ...], /) -> None:
    for directory in paths:
        if directory not in sys.path:
            site.addsitedir(directory)


def _require(checks: tuple[tuple[bool, str], ...], /) -> None:
    match tuple(message for refused, message in checks if refused):
        case ():
            pass
        case failures:
            raise RuntimeError("\n".join(failures))


def _ui_pytest(args: list[str], /, *, measured: bool) -> Generator[float, None, int]:
    import pytest

    from _pytest.config import _prepareconfig, ConftestImportFailure, PluginImportFailure, print_conftest_import_error, print_plugin_import_error, print_usage_error
    from _pytest.outcomes import Exit
    from _pytest.runner import call_and_report, check_interactive_exception, get_reraise_exceptions, show_test_item
    from _pytest.timing import Instant
    from _pytest.warnings import catch_warnings_for_item

    resume = pytest.StashKey[Callable[[], None]]()

    class TimerCalls:
        @staticmethod
        @pytest.hookimpl(tryfirst=True)
        def pytest_pyfunc_call(pyfuncitem: pytest.Function) -> bool | None:
            advance = pyfuncitem.stash.get(resume, None)
            if advance is None:
                return None
            advance()
            return True

    def warnings_for(item: pytest.Item, /) -> AbstractContextManager[None]:
        return catch_warnings_for_item(item.config, item.ihook, "runtest", item=item) if item.config.pluginmanager.has_plugin("warnings") else nullcontext()

    def delays(item: pytest.Function, /) -> Generator[float]:
        with closing(item.obj(**{name: item.funcargs[name] for name in item._fixtureinfo.argnames})) as steps:
            for interval in steps:
                match interval:
                    case None:
                        yield 0.0
                    case int() | float() if isfinite(interval) and interval >= 0:
                        yield float(interval)
                    case _:
                        raise ValueError(f"{item.nodeid} yielded an invalid Blender timer interval {interval!r}")

    def stepped(item: pytest.Function, /) -> Generator[float]:
        hooks = item.ihook
        call_hook = partial(hooks.pytest_runtest_call, item=item)
        reraise = get_reraise_exceptions(item.config)
        with closing(delays(item)) as steps:
            delay: float | None

            def advance() -> None:
                nonlocal delay
                delay = next(steps, None)

            instant = Instant()
            item.stash[resume] = advance
            try:
                while True:
                    delay = None
                    with warnings_for(item):
                        call = pytest.CallInfo.from_call(call_hook, when="call", reraise=reraise)
                    if call.excinfo is not None or delay is None:
                        break
                    yield delay
            finally:
                del item.stash[resume]

        elapsed = instant.elapsed()
        outcome = pytest.CallInfo(result=None, excinfo=call.excinfo, start=elapsed.start.time, stop=elapsed.stop.time, duration=elapsed.seconds, when="call", _ispytest=True)
        report: pytest.TestReport = hooks.pytest_runtest_makereport(item=item, call=outcome)
        hooks.pytest_runtest_logreport(report=report)
        if check_interactive_exception(outcome, report):
            hooks.pytest_exception_interact(node=item, call=outcome, report=report)

    def run_item(item: pytest.Item, nextitem: pytest.Item | None, /) -> Generator[float]:
        if not isinstance(item, pytest.Function) or not inspect.isgeneratorfunction(item.obj):
            if measured:
                raise pytest.UsageError(f"Viewport benchmark {item.nodeid} must yield to Blender's event loop")
            item.ihook.pytest_runtest_protocol(item=item, nextitem=nextitem)
            return

        item.ihook.pytest_runtest_logstart(nodeid=item.nodeid, location=item.location)
        try:
            with warnings_for(item):
                setup = call_and_report(item, "setup")
                setup_only = item.config.getoption("setuponly", False)
                if setup.passed and item.config.getoption("setupshow", False):
                    show_test_item(item, add_space=not setup_only)
            if setup.passed and not setup_only:
                yield from stepped(item)
        finally:
            failure = sys.exception()
            try:
                with warnings_for(item):
                    call_and_report(item, "teardown", nextitem=None if failure is not None or item.session.shouldfail or item.session.shouldstop else nextitem)
                item.ihook.pytest_runtest_logfinish(nodeid=item.nodeid, location=item.location)
            except BaseException as cleanup_failure:
                if failure is None:
                    raise
                failure.add_note("".join(format_exception(cleanup_failure, chain=False)).rstrip())
            finally:
                item.funcargs.clear()

    def run_session(config: pytest.Config, /) -> Generator[float, None, int]:
        session = pytest.Session.from_config(config)
        session.exitstatus = pytest.ExitCode.OK
        started = False
        try:
            config._do_configure()
            config.hook.pytest_sessionstart(session=session)
            started = True
            config.hook.pytest_collection(session=session)
            if config.option.collectonly or (session.testsfailed and not config.option.continue_on_collection_errors):
                config.hook.pytest_runtestloop(session=session)
            else:
                for index, item in enumerate(session.items, start=1):
                    yield from run_item(item, session.items[index] if index < len(session.items) else None)
                    if session.shouldfail:
                        raise session.Failed(session.shouldfail)
                    if session.shouldstop:
                        raise session.Interrupted(session.shouldstop)
                    if index < len(session.items):
                        yield 0.0
            if session.testsfailed:
                session.exitstatus = pytest.ExitCode.TESTS_FAILED
            elif not session.testscollected:
                session.exitstatus = pytest.ExitCode.NO_TESTS_COLLECTED
        except session.Failed:
            session.exitstatus = pytest.ExitCode.TESTS_FAILED
        except (KeyboardInterrupt, Exit) as interrupted:
            session.exitstatus = interrupted.returncode if isinstance(interrupted, Exit) and interrupted.returncode is not None else pytest.ExitCode.INTERRUPTED
            if not started:
                print_exception(interrupted)
            config.hook.pytest_keyboard_interrupt(excinfo=pytest.ExceptionInfo.from_current())
        except pytest.UsageError:
            session.exitstatus = pytest.ExitCode.USAGE_ERROR
            raise
        except GeneratorExit:
            session.exitstatus = pytest.ExitCode.INTERNAL_ERROR
            raise
        except BaseException:
            session.exitstatus = pytest.ExitCode.INTERNAL_ERROR
            try:
                config.notify_exception(pytest.ExceptionInfo.from_current(), config.option)
            except Exit as requested:
                sys.stderr.write(f"{type(requested).__name__}: {requested}\n")
                if requested.returncode is not None:
                    session.exitstatus = requested.returncode
        finally:
            os.chdir(session.startpath)
            if started:
                try:
                    config.hook.pytest_sessionfinish(session=session, exitstatus=session.exitstatus)
                except Exit as requested:
                    sys.stderr.write(f"{type(requested).__name__}: {requested}\n")
                    if requested.returncode is not None:
                        session.exitstatus = requested.returncode
        return int(session.exitstatus)

    with pytest.MonkeyPatch.context() as environment:
        environment.setenv("PYTEST_VERSION", pytest.__version__)
        try:
            if args.count("--version") + args.count("-V") == 1:
                return int(pytest.main(args))
            config = _prepareconfig(args, [TimerCalls()])
            try:
                if config.option.help or config.option.version:
                    return int(config.hook.pytest_cmdline_main(config=config))
                return (yield from run_session(config))
            finally:
                config._ensure_unconfigure()
        except (pytest.UsageError, ConftestImportFailure) as error:
            match error:
                case ConftestImportFailure():
                    print_conftest_import_error(error, sys.stderr)
                case _:
                    print_usage_error(error, sys.stderr)
            return pytest.ExitCode.USAGE_ERROR
        except PluginImportFailure as error:
            print_plugin_import_error(error, sys.stderr)
            return pytest.ExitCode.INTERNAL_ERROR
        except GeneratorExit:
            raise
        except KeyboardInterrupt:
            print_exc()
            return pytest.ExitCode.INTERRUPTED
        except BaseException:
            print_exc()
            return pytest.ExitCode.INTERNAL_ERROR


def main() -> None:
    """Bootstraps pytest inside Blender using the arguments passed by `runner.py`."""
    import bpy

    started = time.perf_counter()
    after_blender = sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else []
    split = after_blender.index("--") if "--" in after_blender else len(after_blender)
    own_args, pytest_args = after_blender[:split], tuple(after_blender[split + 1 :])
    parser = argparse.ArgumentParser(prog=Path(__file__).stem, allow_abbrev=False)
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
    repositories = tuple(repo for repo in preferences.extensions.repos if repo.module == "user_default")
    if len(repositories) != 1:
        raise RuntimeError(f"Expected one user_default extension repository in the isolated profile, found {len(repositories)}")
    (repository,) = repositories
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
                *(("-p", "no:memray") if sys.platform != "win32" else ()),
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
        with NamedTemporaryFile(dir=verdict_path.parent, delete_on_close=False) as stream:
            stream.write(msgspec.json.format(msgspec.json.encode(verdict), indent=2) + b"\n")
            stream.close()
            Path(stream.name).replace(verdict_path)

    def drive_ui_session() -> None:
        steps = _ui_pytest(full_args, measured=measured)
        preferences.view.show_splash = False

        def window() -> bpy.types.Window:
            manager = bpy.context.window_manager
            if manager is None or not manager.windows:
                raise RuntimeError("Blender UI window closed before pytest completed")
            return manager.windows[0]

        def tick() -> float | None:
            try:
                with bpy.context.temp_override(window=window()):
                    return next(steps)
            except StopIteration as completed:
                code = completed.value
            except BaseException as failure:
                code = pytest.ExitCode.INTERRUPTED if isinstance(failure, KeyboardInterrupt) else pytest.ExitCode.INTERNAL_ERROR
                try:
                    steps.close()
                except BaseException as cleanup_failure:
                    failure.add_note("".join(format_exception(cleanup_failure, chain=False)).rstrip())
                print_exception(failure)

            try:
                _record_verdict(code)
            except BaseException:
                code = pytest.ExitCode.INTERNAL_ERROR
                print_exc()

            try:
                with bpy.context.temp_override(window=window()):
                    if "FINISHED" in bpy.ops.wm.quit_blender():
                        return None
            except Exception:
                print_exc()
            sys.exit(code or pytest.ExitCode.INTERNAL_ERROR)

        bpy.app.timers.register(tick, persistent=True)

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
