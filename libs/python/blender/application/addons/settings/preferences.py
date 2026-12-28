"""Blender preference forms for log export and edit history."""

import datetime
from typing import Annotated

import bpy
from expression import NOTHING, Option, Some
from rasm.telemetry.otlp import Collector
from structlog.stdlib import LEVEL_TO_NAME

from rasm.datablocks.rna.enums import enum_items
from rasm.records.history import Retention
from rasm.telemetry.settings import LogSettings

# --- [VALUES] ---------------------------------------------------------------------------

LOG_DEFAULTS = LogSettings()
RETENTION_DEFAULTS = Retention()

# --- [TYPES] ----------------------------------------------------------------------------


class LogPreferences(bpy.types.PropertyGroup):
    """Extension log level, rotation, and direct OTLP HTTP collector preferences."""

    level: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Level", description="Least severe entry logged", items=enum_items((name, name.title(), None) for _, name in sorted(LEVEL_TO_NAME.items())), default=LOG_DEFAULTS.level
        ),
    ]
    size: Annotated[int, bpy.props.IntProperty(name="Size", description="Megabytes log file reaches before rotating", min=1, soft_max=1024, default=LOG_DEFAULTS.size >> 20)]
    age: Annotated[
        float,
        bpy.props.FloatProperty(
            name="Age",
            description="Days log file reaches before rotating",
            min=datetime.timedelta(seconds=1) / datetime.timedelta(days=1),
            soft_max=365.0,
            default=LOG_DEFAULTS.age / datetime.timedelta(days=1),
        ),
    ]
    files: Annotated[int, bpy.props.IntProperty(name="Files", description="Rotated log files kept", min=1, soft_max=100, default=LOG_DEFAULTS.files)]
    use_export: Annotated[bool, bpy.props.BoolProperty(name="Export", description="Send operator and command spans to OpenTelemetry collector while online access is allowed")]
    endpoint: Annotated[str, bpy.props.StringProperty(name="Collector", description="OTLP HTTP traces URL of collector, empty for the OTEL_EXPORTER_OTLP variables and their default")]
    timeout: Annotated[float, bpy.props.FloatProperty(name="Export Timeout", description="Seconds one export holds interface at most", unit="TIME_ABSOLUTE", min=0.1, max=60.0, default=1.0)]

    @property
    def settings(self) -> LogSettings:
        """Build the log settings selected in preferences."""
        return LogSettings(level=self.level, size=self.size << 20, age=datetime.timedelta(days=self.age), files=self.files)

    @property
    def collector(self) -> Option[Collector]:
        """Collector record while export is on, `Nothing` while off."""
        return Some(Collector(endpoint=self.endpoint or None, timeout=self.timeout)) if self.use_export else NOTHING


class RetentionSettings(bpy.types.PropertyGroup):
    """History capacity and merge interval of extension preferences, read as the retention record."""

    capacity: Annotated[int, bpy.props.IntProperty(name="Capacity", description="Entries kept, newest first. Zero disables history", min=0, soft_max=100, default=RETENTION_DEFAULTS.capacity)]
    interval: Annotated[
        float,
        bpy.props.FloatProperty(
            name="Merge Interval", description="Seconds within which next entry replaces newest", unit="TIME_ABSOLUTE", min=0.0, soft_max=600.0, default=RETENTION_DEFAULTS.interval.total_seconds()
        ),
    ]

    @property
    def retention(self) -> Retention:
        """Read the configured retention policy."""
        return Retention(capacity=self.capacity, interval=datetime.timedelta(seconds=self.interval))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LogPreferences", "RetentionSettings"]
