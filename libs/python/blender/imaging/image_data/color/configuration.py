"""Paths to Blender's OpenColorIO configuration."""

import os
from pathlib import Path
from typing import Final

import bpy
from expression import option
import PyOpenColorIO

from rasm.records.faults import Fault, Outcome, Reason

CONFIG_FILE: Final = PyOpenColorIO.OCIO_CONFIG_DEFAULT_NAME + PyOpenColorIO.OCIO_CONFIG_DEFAULT_FILE_EXT
COLOR_MANAGEMENT: Final = "colormanagement"


def bundled_config() -> Outcome[Path]:
    """Finds the system configuration in an override, portable install or shared resource directory."""
    override = option.of_optional(os.environ.get("BLENDER_SYSTEM_DATAFILES")).filter(bool).map(Path)
    roots = (Path(root) / "datafiles" for kind in ("LOCAL", "SYSTEM") if (root := bpy.utils.resource_path(kind)))
    files = (directory / COLOR_MANAGEMENT / CONFIG_FILE for directory in (*override.to_list(), *roots))
    return option.of_optional(next(filter(Path.is_file, files), None)).to_result_with(lambda: Fault.of(Reason.ABSENT, COLOR_MANAGEMENT, member=CONFIG_FILE))


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["COLOR_MANAGEMENT", "CONFIG_FILE", "bundled_config"]
