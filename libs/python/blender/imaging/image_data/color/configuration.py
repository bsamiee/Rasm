"""Paths to Blender's OpenColorIO configuration."""

from itertools import chain
import os
from pathlib import Path
from typing import Final

import bpy
from expression import option
import PyOpenColorIO

from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

CONFIG_FILE: Final = PyOpenColorIO.OCIO_CONFIG_DEFAULT_NAME + PyOpenColorIO.OCIO_CONFIG_DEFAULT_FILE_EXT
COLOR_MANAGEMENT: Final = "colormanagement"

# --- [OPERATIONS] -----------------------------------------------------------------------


def bundled_config() -> Outcome[Path]:
    """Finds the system configuration in an override, portable install or shared resource directory."""
    override = (Path(root) for root in (os.environ.get("BLENDER_SYSTEM_DATAFILES", ""),) if root)
    roots = (Path(root) / "datafiles" for kind in ("LOCAL", "SYSTEM") if (root := bpy.utils.resource_path(kind)))
    files = (directory / COLOR_MANAGEMENT / CONFIG_FILE for directory in chain(override, roots))
    return option.of_optional(next(filter(Path.is_file, files), None)).to_result_with(lambda: Fault.of(Reason.ABSENT, COLOR_MANAGEMENT, member=CONFIG_FILE))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["bundled_config"]
