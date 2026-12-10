"""CLI settings, folder resolution, invocation execution, span status, and process telemetry wiring in `rasm_cli`."""

from collections.abc import Callable, Iterator
import os
from pathlib import Path
from typing import Annotated

import anyio
from cyclopts import App, Parameter
from expression import Error, Ok
import msgspec
from opentelemetry.sdk.trace import ReadableSpan
from opentelemetry.semconv.attributes.error_attributes import ERROR_TYPE
from opentelemetry.test.globals_test import reset_logging_globals, reset_metrics_globals, reset_trace_globals
from opentelemetry.trace import StatusCode
from platformdirs import PlatformDirs, PlatformDirsABC
import pytest
import sysexits

from rasm_cli import Folder, invoked, Settings
from rasm_records import Fault, Outcome, Reason
from rasm_telemetry import LogSettings

# --- [CONSTANTS] ------------------------------------------------------------------------

_QUIET = {"OTEL_TRACES_EXPORTER": "none", "OTEL_METRICS_EXPORTER": "none", "OTEL_LOGS_EXPORTER": "none", "OTEL_PYTHON_DISABLED_INSTRUMENTATIONS": "system_metrics"}

# --- [MODELS] ---------------------------------------------------------------------------


class _Payload(msgspec.Struct, frozen=True, kw_only=True):
    label: str
    folder: str


# --- [OPERATIONS] -----------------------------------------------------------------------


def _entries(path: Path, /) -> list[dict[str, object]]:
    return [msgspec.json.decode(line, type=dict[str, object]) for line in path.read_bytes().splitlines()]


@pytest.mark.parametrize(
    "kind, expected",
    [
        (Folder.LOG, lambda platform: platform.user_log_path),
        (Folder.IMAGE, lambda platform: platform.user_cache_path / "image"),
        (Folder.VIDEO, lambda platform: platform.user_cache_path / "video"),
        (Folder.AUDIO, lambda platform: platform.user_cache_path / "audio"),
        (Folder.CACHE, lambda platform: platform.user_cache_path),
        (Folder.STATE, lambda platform: platform.user_state_path),
        (Folder.RUNTIME, lambda platform: platform.user_runtime_path),
    ],
)
def test_default_folders_derive_from_platformdirs(kind: Folder, expected: Callable[[PlatformDirsABC], Path]) -> None:
    """With no directory overrides set, every `Folder` resolves to its platform per-user directory."""
    assert Settings().folder(kind, "probe-tool") == expected(PlatformDirs("probe-tool", appauthor=False))


@pytest.mark.parametrize("kind", [Folder.LOG, Folder.IMAGE, Folder.VIDEO, Folder.AUDIO])
def test_output_dir_routes_media_and_log_folders_and_expands_tilde(kind: Folder) -> None:
    """Setting `output_dir` places log, image, video, and audio in named subfolders under the expanded output path."""
    resolved = Settings(output_dir=Path("~/rasm-probe-out")).folder(kind, "probe-tool")
    assert resolved == Path("~/rasm-probe-out").expanduser() / kind


@pytest.mark.parametrize(
    "kind, settings",
    [
        (Folder.CACHE, Settings(output_dir=Path("/ignored"), cache_dir=Path("~/custom"))),
        (Folder.STATE, Settings(output_dir=Path("/ignored"), state_dir=Path("~/custom"))),
        (Folder.RUNTIME, Settings(output_dir=Path("/ignored"), runtime_dir=Path("~/custom"))),
    ],
)
def test_per_user_folder_overrides_expand_tilde_and_ignore_output_dir(kind: Folder, settings: Settings) -> None:
    """`cache_dir`, `state_dir`, and `runtime_dir` expand `~` and take precedence even when `output_dir` is set."""
    assert settings.folder(kind, "probe-tool") == Path("~/custom").expanduser()
    assert Settings(output_dir=Path("/ignored")).folder(kind, "probe-tool") == Settings().folder(kind, "probe-tool")


def _attributes(record: dict[str, object], /) -> dict[str, object]:
    raw = record["attributes"]
    assert isinstance(raw, dict)
    return raw


def test_sync_invocation_injects_folder_writes_json_and_names_span(probe_app: App, tmp_path: Path, capfd: pytest.CaptureFixture[str]) -> None:
    """A sync command receives unparsed `Folder` parameters, writes JSON lines, logs lifecycle entries, names its span `{tool} {command}`, and exits zero."""
    cache = tmp_path / "cache"
    settings = Settings(output_dir=tmp_path / "out", cache_dir=cache, log=LogSettings(level="debug"))
    with invoked(probe_app, ("emit", "alpha"), settings) as invocation:
        assert invocation.folder(Folder.CACHE) == cache
        with pytest.raises(SystemExit) as exited_with:
            anyio.run(invocation.run)
        span = invocation.span
    assert exited_with.value.code == 0
    captured = capfd.readouterr()
    assert not captured.err
    assert msgspec.json.Decoder(_Payload).decode_lines(captured.out) == [_Payload(label="alpha", folder=str(cache))]
    assert isinstance(span, ReadableSpan)
    assert span.name == "probe emit"
    assert span.status.status_code is StatusCode.UNSET
    records = _entries(tmp_path / "out" / "log" / "probe.log")
    assert [(record["body"], _attributes(record).get("status")) for record in records if record["scope"] == "probe"] == [("Command started", None), ("Command ended", 0)]


def test_async_invocation_awaits_command_and_injects_output_subfolder(probe_app: App, tmp_path: Path, capfd: pytest.CaptureFixture[str]) -> None:
    """An async command is awaited, receives its `output_dir / image` folder, and writes its tuple items as JSON lines."""
    settings = Settings(output_dir=tmp_path / "out")
    with invoked(probe_app, ("fetch", "beta"), settings) as invocation:
        with pytest.raises(SystemExit) as exited_with:
            anyio.run(invocation.run)
        span = invocation.span
    assert exited_with.value.code == 0
    captured = capfd.readouterr()
    assert not captured.err
    assert msgspec.json.Decoder(_Payload).decode_lines(captured.out) == [_Payload(label="beta", folder=str(tmp_path / "out" / "image"))]
    assert isinstance(span, ReadableSpan)
    assert span.name == "probe fetch"


def test_refused_invocation_records_span_error_logs_faults_and_exits_with_sysexit(probe_app: App, tmp_path: Path, capfd: pytest.CaptureFixture[str]) -> None:
    """A refused command writes faults to stderr, logs structured refusal entries, marks the span `ERROR` with `error.type`, and exits with the first fault's code."""
    settings = Settings(output_dir=tmp_path / "out")
    with invoked(probe_app, ("refuse",), settings) as invocation:
        with pytest.raises(SystemExit) as exited_with:
            anyio.run(invocation.run)
        span = invocation.span
    assert exited_with.value.code == sysexits.EX_NOINPUT
    captured = capfd.readouterr()
    assert not captured.out
    assert captured.err.splitlines() == ["input is unreadable. missing", "stage failed. halted"]
    assert isinstance(span, ReadableSpan)
    assert span.status.status_code is StatusCode.ERROR
    assert span.status.description == "input is unreadable. missing"
    assert dict(span.attributes or {})[ERROR_TYPE] == Reason.UNREADABLE.name
    records = [record for record in _entries(tmp_path / "out" / "log" / "probe.log") if record["scope"] == "probe"]
    assert [(record["body"], _attributes(record).get("reason"), _attributes(record).get("subject"), _attributes(record).get("status")) for record in records] == [
        ("Command refused", Reason.UNREADABLE.name, "input", None),
        ("Command refused", Reason.FAILED.name, "stage", None),
        ("Command ended", None, None, sysexits.EX_NOINPUT),
    ]


def test_stderr_log_target_writes_json_entries_to_stderr_without_creating_log_file(probe_app: App, tmp_path: Path, capfd: pytest.CaptureFixture[str]) -> None:
    """`log_target='stderr'` streams structured JSON entries to stderr and creates no log file on disk."""
    settings = Settings(output_dir=tmp_path / "out", log_target="stderr")
    with invoked(probe_app, ("--unknown-token",), settings) as invocation:
        span = invocation.span
        with pytest.raises(SystemExit) as exited_with:
            invocation.ended(Ok(0))
    assert exited_with.value.code == 0
    assert isinstance(span, ReadableSpan)
    assert span.name == "probe"
    assert not (tmp_path / "out" / "log" / "probe.log").exists()
    captured = capfd.readouterr()
    assert not captured.out
    lines = [msgspec.json.decode(line, type=dict[str, object]) for line in captured.err.splitlines()]
    assert any(line["scope"] == "probe" and line["body"] == "Command ended" and _attributes(line)["status"] == 0 for line in lines)


def test_unrecognized_log_target_and_level_warn_and_fall_back_to_file(probe_app: App, tmp_path: Path) -> None:
    """An unknown `log_target` and unknown `log.level` each emit a `'Setting unrecognized'` warning and fall back to the file target."""
    settings = Settings(output_dir=tmp_path / "out", log_target="syslog", log=LogSettings(level="bogus"))
    with invoked(probe_app, (), settings):
        pass
    records = _entries(tmp_path / "out" / "log" / "probe.log")
    warnings = [(_attributes(record)["variable"], _attributes(record)["value"], _attributes(record)["accepted"]) for record in records if record["body"] == "Setting unrecognized"]
    assert warnings == [("PROBE_LOG_TARGET", "syslog", "file stderr"), ("PROBE_LOG_LEVEL", "bogus", "critical exception error warn warning info debug notset")]


def test_unwritable_log_folder_exits_cantcreat(probe_app: App, tmp_path: Path, capfd: pytest.CaptureFixture[str]) -> None:
    """When the log folder cannot be created, `invoked` writes an `UNWRITABLE` fault to stderr and exits `EX_CANTCREAT`."""
    blocker = tmp_path / "not-a-dir"
    blocker.write_text("occupied", encoding="utf-8")
    settings = Settings(output_dir=blocker)
    with pytest.raises(SystemExit) as exited_with, invoked(probe_app, ("emit",), settings):
        pass
    assert exited_with.value.code == sysexits.EX_CANTCREAT
    captured = capfd.readouterr()
    assert not captured.out
    assert captured.err.startswith("probe is unwritable.")


def test_invalid_otel_exporter_exits_dataerr(probe_app: App, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capfd: pytest.CaptureFixture[str]) -> None:
    """When the OpenTelemetry SDK refuses an exporter setting, `invoked` writes an `INVALID` fault to stderr and exits `EX_DATAERR`."""
    monkeypatch.setenv("OTEL_TRACES_EXPORTER", "nonexistent_exporter_xyz")
    settings = Settings(output_dir=tmp_path / "out")
    with pytest.raises(SystemExit) as exited_with, invoked(probe_app, ("emit",), settings):
        pass
    assert exited_with.value.code == sysexits.EX_DATAERR
    captured = capfd.readouterr()
    assert not captured.out
    assert captured.err.startswith("probe is invalid.")


def test_invalid_otel_config_file_exits_dataerr(probe_app: App, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capfd: pytest.CaptureFixture[str]) -> None:
    """When `OTEL_CONFIG_FILE` points to an invalid configuration file, `invoked` exits `EX_DATAERR` with an `INVALID` fault."""
    config = tmp_path / "bad-otel.yaml"
    config.write_text("file_format: '0.0'\n", encoding="utf-8")
    monkeypatch.setenv("OTEL_CONFIG_FILE", str(config))
    settings = Settings(output_dir=tmp_path / "out")
    with pytest.raises(SystemExit) as exited_with, invoked(probe_app, ("emit",), settings):
        pass
    assert exited_with.value.code == sysexits.EX_DATAERR
    captured = capfd.readouterr()
    assert not captured.out
    assert captured.err.startswith("probe is invalid.")


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture
def probe_app(monkeypatch: pytest.MonkeyPatch) -> Iterator[App]:
    """Yields a cyclopts probe app under quiet OTel env vars and resets global OTel providers around each test."""
    for name in [name for name in os.environ if name.startswith(("OTEL_", "TRACEPARENT", "BAGGAGE"))]:
        monkeypatch.delenv(name)
    for name, value in _QUIET.items():
        monkeypatch.setenv(name, value)
    reset_trace_globals()
    reset_metrics_globals()
    reset_logging_globals()
    app = App(name="probe", version="2.4.0")

    @app.command
    def emit(label: str, *, cache: Annotated[Path, Parameter(parse=False)]) -> Outcome[_Payload]:
        return Ok(_Payload(label=label, folder=str(cache)))

    @app.command
    async def fetch(label: str, *, image: Annotated[Path, Parameter(parse=False)]) -> Outcome[tuple[_Payload, ...]]:
        await anyio.lowlevel.checkpoint()
        return Ok((_Payload(label=label, folder=str(image)),))

    @app.command
    def refuse() -> Outcome[int]:
        return Error((Fault(reason=Reason.UNREADABLE, subject="input", cause="missing"), Fault(reason=Reason.FAILED, subject="stage", cause="halted")))

    yield app
    reset_trace_globals()
    reset_metrics_globals()
    reset_logging_globals()
