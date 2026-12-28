"""Spans, structured log lines and their export for an add-on that asks for them."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
import datetime
import logging
from pathlib import Path
from typing import Annotated, ClassVar, override

import bpy
from expression import Ok, option
from expression.extra.result import catch
import msgspec
from opentelemetry import trace
from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor
from structlog.stdlib import BoundLogger, LEVEL_TO_NAME

from rasm.addons.lifecycle.logs import Log
from rasm.addons.registration.lifetimes import EventListeners
from rasm.datablocks.rna.enums import enum_items
from rasm.records.faults import Fault, Faults, Outcome, Reason, typed
from rasm.telemetry.logs import logger
from rasm.telemetry.package import instrument_package
from rasm.telemetry.process import instrument_process
from rasm.telemetry.settings import LogSettings
from rasm.telemetry.spans import record_result

# --- [VALUES] ---------------------------------------------------------------------------

DEFAULTS = LogSettings()

# --- [TYPES] ----------------------------------------------------------------------------


class Choices(msgspec.Struct, frozen=True, kw_only=True):
    """Log settings, with the address and timeout in seconds of a collector while export is on."""

    settings: LogSettings
    export: tuple[str, float] | None = None


class LogPreferences(bpy.types.PropertyGroup):
    """Log level, rotation and OTLP collector in the extension's preferences."""

    level: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Level", description="Least severe entry logged", items=enum_items((name, name.title(), None) for _, name in sorted(LEVEL_TO_NAME.items())), default=DEFAULTS.level
        ),
    ]
    size: Annotated[int, bpy.props.IntProperty(name="Size", description="Megabytes log file reaches before rotating", min=1, soft_max=1024, default=DEFAULTS.size >> 20)]
    age: Annotated[
        float,
        bpy.props.FloatProperty(
            name="Age",
            description="Days log file reaches before rotating",
            min=datetime.timedelta(seconds=1) / datetime.timedelta(days=1),
            soft_max=365.0,
            default=DEFAULTS.age / datetime.timedelta(days=1),
        ),
    ]
    files: Annotated[int, bpy.props.IntProperty(name="Files", description="Rotated log files kept", min=1, soft_max=100, default=DEFAULTS.files)]
    use_export: Annotated[bool, bpy.props.BoolProperty(name="Export", description="Send operator and command spans to OpenTelemetry collector while online access is allowed")]
    endpoint: Annotated[str, bpy.props.StringProperty(name="Collector", description="OTLP HTTP traces URL of collector, empty for the OTEL_EXPORTER_OTLP variables and their default")]
    timeout: Annotated[float, bpy.props.FloatProperty(name="Export Timeout", description="Seconds one export holds interface at most", unit="TIME_ABSOLUTE", min=0.1, max=60.0, default=1.0)]

    def chosen(self) -> Choices:
        """Return the settings as they stand, with the collector while export is on and Blender may go online."""
        return Choices(
            settings=LogSettings(level=self.level, size=self.size << 20, age=datetime.timedelta(days=self.age), files=self.files),
            export=(self.endpoint, self.timeout) if self.use_export and bpy.app.online_access else None,
        )


class Telemetry(Log):
    """Log whose lines are structured entries and whose operators and commands are spans, exported to a collector chosen in preferences."""

    __slots__ = ("_choices", "_package", "_provider", "tracer")

    preferences: ClassVar[type[bpy.types.PropertyGroup] | None] = LogPreferences

    def __init__(self, package: str, folder: Path, /, *, service: str, version: str, listeners: EventListeners | None = None) -> None:
        """Associate the logger and tracer with the installed extension."""
        super().__init__(package, folder, service=service, version=version, listeners=listeners)
        self.tracer, self._package = trace.get_tracer(package), ExitStack()
        self._choices = Choices(settings=LogSettings())
        self._provider: TracerProvider | None = None

    @staticmethod
    @override
    def bound_logger(package: str, /) -> BoundLogger:
        """Return the logger whose entries render as JSON lines."""
        return logger(package)

    @override
    def handler(self, path: Path, /) -> logging.Handler:
        """Return the handler writing JSON lines under the current settings, service and version."""
        return self._choices.settings.handler(path, service=self.service, version=self.version)

    # --- [LIFECYCLE]

    @override
    def acquire(self, stack: ExitStack, /) -> None:
        """Open the log and tracer, exporting the spans held when Blender saves or ends a render."""
        handlers = bpy.app.handlers

        def flushed(*_: object) -> None:
            if self._provider is not None:
                self._provider.force_flush()

        stack.callback(self._released)
        self._instrumented(msgspec.structs.replace(self._choices, export=None))
        self._listeners.attached(stack, flushed, handlers.save_post, handlers.render_complete, handlers.render_cancel)

    def _instrumented(self, chosen: Choices, /) -> None:
        package = self.logger.name
        self._released()
        with ExitStack() as stack:
            provider = stack.enter_context(
                instrument_package(
                    package,
                    self.folder,
                    service=self.service,
                    version=self.version,
                    settings=chosen.settings,
                    exporter=OTLPSpanExporter(endpoint=chosen.export[0] or None, timeout=chosen.export[1]) if chosen.export is not None else None,
                    export_allowed=lambda: bpy.app.online_access,
                )
            )
            self.tracer, self._provider, self._choices = provider.get_tracer(package), provider, chosen
            self._package.push(stack.pop_all())

    def _released(self) -> None:
        self._provider = None
        self._package.close()

    @override
    def configure(self, held: bpy.types.PropertyGroup, /) -> Outcome[None]:
        """Open the log again when its preferences or online access changed, keeping the one before where the new file is refused."""

        def reopened(chosen: Choices) -> Outcome[None]:
            previous = self._choices
            return Ok(None) if chosen == previous and self._provider is not None else catch(self._instrumented, exception=OSError)(chosen).map_error(lambda error: self._restored(previous, error))

        return typed(LogPreferences, self.service, held).map(LogPreferences.chosen).bind(reopened)

    def _restored(self, previous: Choices, error: OSError, /) -> Faults:
        self._instrumented(previous)
        return Fault.of(Reason.UNWRITABLE, self.path, error)

    # --- [OPERATIONS]

    @override
    def traced[T](self, name: str, operation: Callable[[], Outcome[T]], /) -> Outcome[T]:
        """Run an operator or command in a span that takes the first fault of a failure."""
        with self.tracer.start_as_current_span(name) as span:
            return record_result(span, operation())

    @override
    @contextmanager
    def commanded(self, command: str, /) -> Generator[None]:
        """Instrument the whole process under the command's own service name while it runs, where online access allows an export."""
        service, chosen, tracer = self.service, self._choices, self.tracer
        self.service = command
        try:
            if bpy.app.online_access:
                self._released()
                processors = tuple(BatchSpanProcessor(OTLPSpanExporter(endpoint=address or None, timeout=timeout)) for address, timeout in option.of_optional(chosen.export).to_list())
                with instrument_process(self.folder, service=command, version=self.version, settings=chosen.settings, packages=(self.logger.name,), span_processors=processors):
                    self.tracer = trace.get_tracer(self.logger.name)
                    yield
            else:
                self._instrumented(msgspec.structs.replace(chosen, export=None))
                yield
        finally:
            self.service, self.tracer = service, tracer
            self._instrumented(chosen)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LogPreferences", "Telemetry"]
