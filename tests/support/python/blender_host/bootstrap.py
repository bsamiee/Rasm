"""Run pytest inside Blender with isolated resources and recorded session evidence."""

from ast import literal_eval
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
from tempfile import gettempdir, TemporaryDirectory
from time import perf_counter_ns
import tomllib
from traceback import format_exception
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    import pytest

    from rasm.blender_host.archive import InstalledOrigins

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(frozen=True, slots=True, kw_only=True)
class Bootstrap:
    """Launch arguments available before the embedded interpreter can import test dependencies."""

    artifacts: str
    mode: str
    launch_ns: int
    site_paths: tuple[str, ...]
    installation: tuple[str, str, str] | None
    install_ns: int | None
    expected_build: str | None
    test_dependencies: bool
    gpu_backend: str | None


# --- [OPERATIONS] -----------------------------------------------------------------------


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


def _keep_subnormals() -> None:
    """Restores the C runtime's default floating-point environment on the main thread, where Blender flushes subnormal values to zero."""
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


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def main() -> None:
    """Runs the child session supplied by the outer launcher."""
    started = perf_counter_ns()
    import bpy

    _keep_subnormals()
    raw, *pytest_args = sys.argv[sys.argv.index("--") + 1 :]
    launch = Bootstrap(**literal_eval(raw))
    artifacts = Path(launch.artifacts)
    scratch = Path(gettempdir())
    python_abi: str | None = sysconfig.get_config_var("SOABI") or sys.implementation.cache_tag

    build = bpy.app.build_hash.decode("ascii")
    preferences = bpy.context.preferences
    raw_resource = os.environ.get("BLENDER_USER_RESOURCES") or ""
    pre_checks = (
        (bool(launch.expected_build) and build != launch.expected_build, f"Blender build {build}, expected {launch.expected_build}"),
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
        if launch.test_dependencies:
            _inject_site_paths(launch.site_paths)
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
        if not launch.test_dependencies:
            _inject_site_paths(launch.site_paths)

        from rasm.blender_host.archive import verify_installed_archive
        from rasm.testing.outcomes import settled

        origins = settled(
            verify_installed_archive(archive, installed, package, library_origins=library_origins, blender_version=bpy.app.version_string, blender_build_hash=build, blender_binary=bpy.app.binary_path)
        )
        return package, origins

    try:
        archive, package, origins = None, None, None
        if launch.installation is None:
            _inject_site_paths(launch.site_paths)
        else:
            source, repository, extension_id = launch.installation
            archive = Path(source)
            package, origins = load_archive(archive, repository, extension_id)

        import msgspec
        import psutil
        import pytest
    except (ImportError, OSError, RuntimeError, ValueError) as failure:
        failure.add_note(f"Blender {build} runs {sys.version.split()[0]} ({python_abi}). Harness site paths: {launch.site_paths!r}")
        raise

    from rasm.blender_host.events import active_window
    from rasm.blender_host.runner import RunMode, SessionVerdict
    from rasm.blender_host.telemetry import peak_rss_bytes, record_pre_teardown_peak

    execution = RunMode(launch.mode)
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
        f"--blender-mode={execution}",
        f"--basetemp={scratch / 'pytest'}",
        "-o",
        f"cache_dir={scratch / 'pytest-cache'}",
        *((f"--blender-gpu-backend={launch.gpu_backend}",) if launch.gpu_backend is not None else ()),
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
            install_seconds=None if launch.install_ns is None else launch.install_ns / 1e9,
            startup_seconds=(started - launch.launch_ns) / 1e9,
            setup_seconds=(pytest_started - started) / 1e9,
            pytest_seconds=(finished - pytest_started) / 1e9,
        )
        with TemporaryDirectory(dir=artifacts) as directory:
            pending = Path(directory) / "session-exit.json"
            pending.write_bytes(msgspec.json.format(msgspec.json.encode(verdict), indent=2) + b"\n")
            pending.replace(artifacts / pending.name)

    def drive_ui_session() -> None:
        callback_errors = (GeneratorExit, KeyboardInterrupt, OSError, ReferenceError, RuntimeError, TypeError, ValueError)
        steps = ui_pytest(full_args, measured=measured)
        preferences.view.show_splash = False

        def tick() -> float | None:
            try:
                with bpy.context.temp_override(window=active_window()):
                    return next(steps)
            except StopIteration as completed:
                code = completed.value
            except callback_errors as failure:
                code = pytest.ExitCode.INTERRUPTED if isinstance(failure, KeyboardInterrupt) else pytest.ExitCode.INTERNAL_ERROR
                if inspect.getgeneratorstate(steps) == inspect.GEN_SUSPENDED:
                    try:
                        steps.throw(failure)
                    except StopIteration as completed:
                        code = completed.value
                    except callback_errors as cleanup_failure:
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
                with bpy.context.temp_override(window=active_window()):
                    if "FINISHED" in bpy.ops.wm.quit_blender():
                        return None
            except (ReferenceError, RuntimeError, ValueError) as failure:
                sys.stderr.writelines(format_exception(failure))
            sys.exit(code or pytest.ExitCode.INTERNAL_ERROR)

        bpy.app.timers.register(tick, persistent=True)

    if bpy.app.background:
        code = int(pytest.main(full_args))
        record_verdict(code)
        if code:
            sys.exit(code)
    else:
        drive_ui_session()


if __name__ == "__main__":
    main()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Bootstrap", "collect_ui_cases", "ui_pytest"]
