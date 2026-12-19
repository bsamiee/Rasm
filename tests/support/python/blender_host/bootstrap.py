"""Run pytest inside Blender with isolated resources and recorded session evidence."""

import argparse
from collections.abc import Callable, Generator
from contextlib import AbstractContextManager, contextmanager, nullcontext
import ctypes
from dataclasses import dataclass
from importlib import import_module
import inspect
from io import StringIO
from itertools import chain, islice
from logging import LogRecord
import os
from pathlib import Path
import site
import sys
import sysconfig
from tempfile import gettempdir, NamedTemporaryFile
from time import perf_counter_ns
import tomllib
from traceback import format_exception
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    import pytest

    from rasm.blender_host.archive import InstalledOrigins


def _inject_site_paths(paths: tuple[str, ...], /) -> None:
    for directory in paths:
        if directory not in sys.path:
            site.addsitedir(directory)


def _require(conditions: tuple[tuple[bool, str], ...], /) -> None:
    match tuple(message for refused, message in conditions if refused):
        case ():
            pass
        case failures:
            raise RuntimeError("\n".join(failures))


def collect_ui_cases[**P, R](collector: "pytest.Module | pytest.Class", name: str, function: Callable[P, R], /) -> "list[pytest.Function]":
    """Builds timer-driven cases using pytest's native fixture and parametrization pipeline."""
    return list(collector._genfunctions(name, function))


def ui_pytest(args: list[str], /, *, measured: bool) -> Generator[float, None, int]:
    """Runs pytest while yielding intervals to Blender between generator test steps."""
    from _pytest.capture import CaptureManager
    from _pytest.config import _prepareconfig, ConftestImportFailure, PluginImportFailure, print_conftest_import_error, print_plugin_import_error, print_usage_error
    from _pytest.logging import caplog_handler_key, caplog_records_key, LoggingPlugin
    from _pytest.outcomes import Exit, TEST_OUTCOME
    from _pytest.runner import call_and_report, check_interactive_exception, get_reraise_exceptions, show_test_item
    from _pytest.timing import Instant
    from _pytest.warnings import catch_warnings_for_item
    import pytest

    @dataclass(slots=True)
    class TimerCall:
        steps: Generator[float | None] | None = None
        delay: float | None = None
        logs: tuple[list[LogRecord], StringIO] | None = None

        @contextmanager
        def capture_logs(self, item: pytest.Function, /) -> Generator[None]:
            handler = item.stash.get(caplog_handler_key, None)
            if handler is None:
                yield
                return
            if self.logs is not None:
                records, stream = self.logs
                records.extend(handler.records)
                stream.write(handler.stream.getvalue())
                item.stash[caplog_records_key]["call"] = handler.records = records
                handler.setStream(stream)
            try:
                yield
            finally:
                self.logs = handler.records, handler.stream

        def advance(self, item: pytest.Function, /) -> None:
            with self.capture_logs(item):
                if self.steps is None:
                    self.steps = item.obj(**{name: item.funcargs[name] for name in item._fixtureinfo.argnames})
                try:
                    interval = next(self.steps)
                except StopIteration:
                    return
                match interval:
                    case None:
                        self.delay = 0.0
                    case int() | float() if 0 <= interval <= sys.float_info.max:
                        self.delay = float(interval)
                    case _:
                        raise ValueError(f"{item.nodeid} yielded an invalid Blender timer interval {interval!r}")

    resume = pytest.StashKey[TimerCall]()

    class TimerCalls:
        @staticmethod
        @pytest.hookimpl(tryfirst=True)
        def pytest_pyfunc_call(pyfuncitem: pytest.Function) -> bool | None:
            if (timer := pyfuncitem.stash.get(resume, None)) is None:
                return None
            timer.advance(pyfuncitem)
            return True

    def warnings_for(item: pytest.Item, /) -> AbstractContextManager[None]:
        return catch_warnings_for_item(item.config, item.ihook, "runtest", item=item) if item.config.pluginmanager.has_plugin("warnings") else nullcontext()

    def logging_for(session: pytest.Session, /) -> AbstractContextManager[None]:
        logging = session.config.pluginmanager.get_plugin("logging-plugin")
        return contextmanager(logging.pytest_runtestloop)(session) if isinstance(logging, LoggingPlugin) else nullcontext()

    def stepped(item: pytest.Function, /) -> Generator[float]:
        hooks = item.ihook
        reraise = get_reraise_exceptions(item.config)
        timer = TimerCall()

        def called() -> object:
            timer.delay = None
            with logging_for(item.session), warnings_for(item):
                return hooks.pytest_runtest_call(item=item)

        instant = Instant()
        item.stash[resume] = timer

        def tick() -> pytest.CallInfo[object]:
            return pytest.CallInfo.from_call(called, when="call", reraise=reraise)

        def close_call(failure: BaseException | None, /) -> pytest.ExceptionInfo[BaseException] | None:
            if (steps := timer.steps) is None or inspect.getgeneratorstate(steps) != inspect.GEN_SUSPENDED:
                return None
            manager = item.config.pluginmanager
            capture = manager.get_plugin("capturemanager")
            logging = manager.get_plugin("logging-plugin")
            try:
                with (
                    logging_for(item.session),
                    warnings_for(item),
                    capture.item_capture("call", item) if isinstance(capture, CaptureManager) else nullcontext(),
                    logging._runtest_for(item, "call") if isinstance(logging, LoggingPlugin) else nullcontext(),
                    timer.capture_logs(item),
                ):
                    steps.close()
            except BaseException as cleanup_failure:
                if failure is not None:
                    failure.add_note("".join(format_exception(cleanup_failure, chain=False)).rstrip())
                elif isinstance(cleanup_failure, reraise):
                    raise
                else:
                    return pytest.ExceptionInfo.from_current()
            return None

        try:
            try:
                call = tick()
                while call.excinfo is None and (delay := timer.delay) is not None:
                    yield delay
                    call = tick()
            finally:
                del item.stash[resume]
        except BaseException as failure:
            close_call(failure)
            raise
        else:
            call.excinfo = close_call(None if call.excinfo is None else call.excinfo.value) or call.excinfo

        elapsed = instant.elapsed()
        call.start, call.stop, call.duration = elapsed.start.time, elapsed.stop.time, elapsed.seconds
        with logging_for(item.session), warnings_for(item):
            report: pytest.TestReport = hooks.pytest_runtest_makereport(item=item, call=call)
            hooks.pytest_runtest_logreport(report=report)
            if check_interactive_exception(call, report):
                hooks.pytest_exception_interact(node=item, call=call, report=report)

    def run_item(item: pytest.Item, nextitem: pytest.Item | None, /) -> Generator[float]:
        if not isinstance(item, pytest.Function) or not inspect.isgeneratorfunction(item.obj):
            if measured:
                raise pytest.UsageError(f"Viewport benchmark {item.nodeid} must yield to Blender's event loop")
            with logging_for(item.session):
                item.ihook.pytest_runtest_protocol(item=item, nextitem=nextitem)
            return

        item.ihook.pytest_runtest_logstart(nodeid=item.nodeid, location=item.location)
        try:
            with logging_for(item.session), warnings_for(item):
                setup = call_and_report(item, "setup")
                setup_only = item.config.getoption("setuponly", default=False)
                if setup.passed and item.config.getoption("setupshow", default=False):
                    show_test_item(item, add_space=not setup_only)
            if setup.passed and not setup_only:
                yield from stepped(item)
        finally:
            failure = sys.exception()
            try:
                with logging_for(item.session), warnings_for(item):
                    call_and_report(item, "teardown", nextitem=None if failure is not None or item.session.shouldfail or item.session.shouldstop else nextitem)
                    item.ihook.pytest_runtest_logfinish(nodeid=item.nodeid, location=item.location)
            except BaseException as cleanup_failure:
                if failure is None:
                    raise
                failure.add_note("".join(format_exception(cleanup_failure, chain=False)).rstrip())
            finally:
                item.funcargs.clear()

    def run_collected_items(session: pytest.Session, /) -> Generator[float]:
        if session.config.option.collectonly or (session.testsfailed and not session.config.option.continue_on_collection_errors):
            session.config.hook.pytest_runtestloop(session=session)
            return

        following_items = chain(islice(session.items, 1, None), (None,))

        for item, following in zip(session.items, following_items, strict=False):
            yield from run_item(item, following)
            match session.shouldfail, session.shouldstop:
                case reason, _ if reason:
                    raise session.Failed(reason)
                case _, reason if reason:
                    raise session.Interrupted(reason)
                case _ if following is not None:
                    yield 0.0
                case _:
                    pass

    def run_session(config: pytest.Config, /) -> Generator[float, None, int]:
        session = pytest.Session.from_config(config)
        session.exitstatus = pytest.ExitCode.OK
        started = False
        try:
            config._do_configure()
            config.hook.pytest_sessionstart(session=session)
            started = True
            config.hook.pytest_collection(session=session)
            yield from run_collected_items(session)
            match session.testsfailed, session.testscollected:
                case 0, 0:
                    session.exitstatus = pytest.ExitCode.NO_TESTS_COLLECTED
                case 0, _:
                    pass
                case _:
                    session.exitstatus = pytest.ExitCode.TESTS_FAILED
        except session.Failed:
            session.exitstatus = pytest.ExitCode.TESTS_FAILED
        except (KeyboardInterrupt, Exit) as interrupted:
            session.exitstatus = interrupted.returncode if isinstance(interrupted, Exit) and interrupted.returncode is not None else pytest.ExitCode.INTERRUPTED
            if not started:
                sys.stderr.writelines(format_exception(interrupted))
            config.hook.pytest_keyboard_interrupt(excinfo=pytest.ExceptionInfo.from_current())
        except pytest.UsageError:
            session.exitstatus = pytest.ExitCode.USAGE_ERROR
            raise
        except GeneratorExit:
            session.exitstatus = pytest.ExitCode.INTERNAL_ERROR
            raise
        except (*TEST_OUTCOME, BaseExceptionGroup, SystemExit):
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
            config = _prepareconfig(args, [TimerCalls()], prog="pytest.main()")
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
        except KeyboardInterrupt as failure:
            sys.stderr.writelines(format_exception(failure))
            return pytest.ExitCode.INTERRUPTED
        except (*TEST_OUTCOME, BaseExceptionGroup, SystemExit) as failure:
            sys.stderr.writelines(format_exception(failure))
            return pytest.ExitCode.INTERNAL_ERROR


def main() -> None:
    """Bootstraps pytest inside Blender using the arguments passed by `runner.py`."""
    started = perf_counter_ns()
    import bpy

    if sys.platform == "darwin":
        runtime = ctypes.CDLL(None)
        runtime.fesetenv(ctypes.byref(ctypes.c_char.in_dll(runtime, "_FE_DFL_ENV")))

    after_blender = sys.argv[sys.argv.index("--") + 1 :] if "--" in sys.argv else []
    split = after_blender.index("--") if "--" in after_blender else len(after_blender)
    own_args, pytest_args = after_blender[:split], tuple(after_blender[split + 1 :])
    parser = argparse.ArgumentParser(prog=Path(__file__).stem, allow_abbrev=False)
    parser.add_argument("--site-path", action="append", default=[])
    parser.add_argument("--expected-build", default=None)
    parser.add_argument("--archive", nargs=3, metavar=("PATH", "REPOSITORY", "ID"))
    parser.add_argument("--test-dependencies", action="store_true")
    parser.add_argument("--artifacts", type=Path, required=True)
    parser.add_argument("--verdict", type=Path, required=True)
    parser.add_argument("--mode", required=True)
    parser.add_argument("--gpu-backend", default=None)
    parser.add_argument("--launch-ns", type=int, required=True)
    parser.add_argument("--install-ns", type=int)
    parsed = parser.parse_args(own_args)
    site_paths = tuple(str(entry) for entry in parsed.site_path)
    expected_build: str | None = parsed.expected_build
    artifacts: Path = parsed.artifacts
    verdict_path: Path = parsed.verdict
    mode: str = parsed.mode
    gpu_backend: str | None = parsed.gpu_backend
    launched: int = parsed.launch_ns
    install_ns: int | None = parsed.install_ns
    scratch = Path(gettempdir())
    python_abi: str | None = sysconfig.get_config_var("SOABI") or sys.implementation.cache_tag

    build = bpy.app.build_hash.decode("ascii")
    preferences = bpy.context.preferences
    raw_resource = os.environ.get("BLENDER_USER_RESOURCES") or ""
    pre_checks = (
        (bool(expected_build) and build != expected_build, f"Blender build {build}, expected {expected_build}"),
        (bpy.app.online_access, "Blender launched with online access enabled"),
        (preferences is None, "Blender context holds no preferences"),
        (not raw_resource, "BLENDER_USER_RESOURCES is not set"),
    )
    _require(pre_checks)
    assert preferences is not None
    resource_root = Path(raw_resource).resolve()
    config_root = Path(bpy.utils.user_resource("CONFIG")).resolve()
    _require(((config_root != resource_root / "config", f"Blender config resource {config_root} does not match isolated profile {resource_root / 'config'}"),))

    def load_archive(archive: Path, repository: str, extension_id: str, /) -> tuple[str, "InstalledOrigins"]:
        match next((repo.directory for repo in preferences.extensions.repos if repo.module == repository), None):
            case None:
                raise RuntimeError(f"Blender has no extension repository {repository!r}")
            case directory:
                repo_dir = Path(directory).resolve()
        expected_dir = resource_root / "extensions" / repository
        _require(((repo_dir != expected_dir, f"{repository} repo {repo_dir} does not match isolated profile {expected_dir}"),))
        installed = repo_dir / extension_id
        vendored_file = installed / "vendored-imports.toml"
        vendored = tomllib.loads(vendored_file.read_text(encoding="utf-8")) if vendored_file.is_file() else {}
        package = f"bl_ext.{repository}.{extension_id}"
        _inject_site_paths(site_paths if parsed.test_dependencies else ())
        if preferences.addons.get(package) is None:
            result = bpy.ops.preferences.addon_enable(module=package)
            _require((("FINISHED" not in result, f"Failed to enable extension {package}: {result}"),))
        library_origins = {name: Path(import_module(f"{package}.{name}").__file__ or "").resolve() for name in vendored}
        mismatches = ((name, found, expected) for name, found in library_origins.items() if not (expected := installed / vendored[name]).is_relative_to(installed) or found != expected)
        match next(mismatches, None):
            case name, found, expected:
                raise RuntimeError(f"{package}.{name} loaded from {found}, expected {expected}")
            case None:
                pass
        _inject_site_paths(() if parsed.test_dependencies else site_paths)

        from rasm.blender_host.archive import verify_installed_archive
        from rasm.testing.outcomes import settled

        origins = settled(
            verify_installed_archive(archive, installed, package, library_origins=library_origins, blender_version=bpy.app.version_string, blender_build_hash=build, blender_binary=bpy.app.binary_path)
        )
        return package, origins

    try:
        archive, package, origins = None, None, None
        if parsed.archive is None:
            _inject_site_paths(site_paths)
        else:
            source, repository, extension_id = parsed.archive
            archive = Path(source)
            package, origins = load_archive(archive, repository, extension_id)

        import msgspec
        import psutil
        import pytest
    except (ImportError, OSError, RuntimeError, ValueError) as failure:
        failure.add_note(f"Blender {build} runs {sys.version.split()[0]} ({python_abi}). Harness site paths: {site_paths!r}")
        raise

    from rasm.blender_host.runner import RunMode, SessionVerdict
    from rasm.blender_host.telemetry import peak_rss_bytes, record_pre_teardown_peak

    execution = RunMode(mode)
    measured = execution.measured
    _require((
        (measured and bool(sys.flags.hash_randomization), "Measured sessions require PYTHONHASHSEED=0"),
        (measured and not sys.flags.no_user_site, "Measured sessions require PYTHONNOUSERSITE=1"),
    ))

    full_args = [
        "-p",
        "rasm.blender_host.plugin",
        *(
            ("-p", "benchmark", f"--benchmark-storage={artifacts}", "-p", "rasm.testing.bench", "-p", "no:randomly", "-p", "no:timeout", *(("-p", "no:memray") if sys.platform != "win32" else ()))
            if measured
            else ()
        ),
        *((f"--blender-archive={archive}",) if archive is not None else ()),
        *((f"--blender-extension={package}",) if package is not None else ()),
        f"--blender-artifacts={artifacts}",
        f"--blender-mode={mode}",
        f"--basetemp={scratch / 'pytest'}",
        "-o",
        f"cache_dir={scratch / 'pytest-cache'}",
        *((f"--blender-gpu-backend={gpu_backend}",) if gpu_backend is not None else ()),
        *pytest_args,
    ]

    pytest_started = perf_counter_ns()

    def record_verdict(exit_code: int) -> None:
        finished = perf_counter_ns()
        peak = record_pre_teardown_peak()
        counters = import_module("rasm.testing.bench").darwin_counters() if measured else None
        verdict = SessionVerdict(
            exit_code=exit_code,
            duration_seconds=(finished - started) / 1e9,
            ru_maxrss_bytes=peak_rss_bytes(),
            blender_version=bpy.app.version_string,
            blender_build_hash=build,
            origins=origins,
            undo_memory_bytes=peak.undo_memory_bytes,
            datablock_counts=dict(peak.datablock_counts),
            phys_footprint_bytes=None if counters is None else counters.lifetime_max_phys_footprint,
            instructions=None if counters is None else counters.instructions,
            pcore_ratio=counters.pcycles / counters.cycles if counters is not None and counters.cycles else None,
            energy_nj=None if counters is None else counters.energy_nj,
            python_version=sys.version.split()[0],
            python_abi=python_abi,
            blender_cache_directory=bpy.app.cachedir,
            install_seconds=None if install_ns is None else install_ns / 1e9,
            startup_seconds=(started - launched) / 1e9,
            setup_seconds=(pytest_started - started) / 1e9,
            pytest_seconds=(finished - pytest_started) / 1e9,
        )
        with NamedTemporaryFile(dir=verdict_path.parent, delete_on_close=False) as stream:
            stream.write(msgspec.json.format(msgspec.json.encode(verdict), indent=2) + b"\n")
            stream.close()
            Path(stream.name).replace(verdict_path)

    def drive_ui_session() -> None:
        steps = ui_pytest(full_args, measured=measured)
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
            except (GeneratorExit, KeyboardInterrupt, OSError, ReferenceError, RuntimeError, TypeError, ValueError) as failure:
                code = pytest.ExitCode.INTERRUPTED if isinstance(failure, KeyboardInterrupt) else pytest.ExitCode.INTERNAL_ERROR
                if inspect.getgeneratorstate(steps) == inspect.GEN_SUSPENDED:
                    try:
                        steps.throw(failure)
                    except StopIteration as completed:
                        code = completed.value
                    except (GeneratorExit, OSError) as cleanup_failure:
                        if cleanup_failure is not failure:
                            failure.add_note("".join(format_exception(cleanup_failure, chain=False)).rstrip())
                        sys.stderr.writelines(format_exception(failure))
                else:
                    sys.stderr.writelines(format_exception(failure))

            try:
                record_verdict(code)
            except (ImportError, KeyboardInterrupt, OSError, ReferenceError, RuntimeError, TypeError, ValueError, psutil.Error) as failure:
                code = pytest.ExitCode.INTERNAL_ERROR
                sys.stderr.writelines(format_exception(failure))

            try:
                with bpy.context.temp_override(window=window()):
                    if "FINISHED" in bpy.ops.wm.quit_blender():
                        return None
            except (ReferenceError, RuntimeError, ValueError) as failure:
                sys.stderr.writelines(format_exception(failure))
            sys.exit(code or pytest.ExitCode.INTERNAL_ERROR)

        bpy.app.timers.register(tick, persistent=True)

    match bpy.app.background:
        case True:
            code = int(pytest.main(full_args))
            record_verdict(code)
            match code:
                case 0:
                    return
                case _:
                    sys.exit(code)
        case False:
            drive_ui_session()


if __name__ == "__main__":
    main()
