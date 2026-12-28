"""Length of an edit history as settings."""

import datetime
from typing import Annotated

import bpy

from rasm.records.history import Retention

# --- [VALUES] ---------------------------------------------------------------------------

DEFAULTS = Retention()

# --- [TYPES] ----------------------------------------------------------------------------


class RetentionSettings(bpy.types.PropertyGroup):
    """Entries an edit history keeps, and the seconds within which two edits become one."""

    capacity: Annotated[int, bpy.props.IntProperty(name="Capacity", description="Entries kept, newest first. Zero disables history", min=0, soft_max=100, default=DEFAULTS.capacity)]
    interval: Annotated[
        float,
        bpy.props.FloatProperty(
            name="Merge Interval", description="Seconds within which next entry replaces newest", unit="TIME_ABSOLUTE", min=0.0, soft_max=600.0, default=DEFAULTS.interval.total_seconds()
        ),
    ]

    @property
    def retention(self) -> Retention:
        """Read the configured retention policy."""
        return Retention(capacity=self.capacity, interval=datetime.timedelta(seconds=self.interval))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RetentionSettings"]
