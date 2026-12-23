"""Parsing and conversion in Blender scene units."""

from functools import partial

import bpy
from expression.extra.result import catch

from rasm.records.faults import Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def length_scale(units: bpy.types.UnitSettings, /) -> float:
    """Returns meters per Blender unit, using the host's unscaled default for a unitless scene."""
    return 1.0 if units.system == bpy.utils.units.systems.NONE else units.scale_length


def parse_length(scene: bpy.types.Scene, source: str) -> Outcome[float]:
    """Parses a length in the scene's unit system and returns Blender units."""
    units = scene.unit_settings
    return (
        catch(bpy.utils.units.to_value, exception=ValueError)(units.system, bpy.utils.units.categories.LENGTH, source.strip(), str_ref_unit=f"1 {units.length_unit}")
        .map(lambda value: value / length_scale(units))
        .map_error(partial(Fault.of, Reason.UNREADABLE, source))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["length_scale", "parse_length"]
