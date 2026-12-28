"""Rigs that follow the light in a picture."""

import bpy
from expression import Option
import PyOpenColorIO

from rasm.image_data.images import read_image
from rasm.lighting_design.rigs.layouts import Matched
from rasm.lighting_design.rigs.placement import Rig
from rasm.rasters.analysis.lighting import Lighting, LightingReading
from rasm.rasters.color.processors import WorkingSpace
from rasm.records.faults import Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def match_rig(matched: Matched, reference: bpy.types.Image, /) -> Outcome[Rig]:
    """Returns the lamps and sky a matched rig takes from a picture, with a fault where the picture holds no light to read."""
    return (
        measure_lighting(reference, PyOpenColorIO.GetCurrentConfig())
        .bind(lambda reading: reading.to_result_with(lambda: Fault.of(Reason.ABSENT, reference, member="light to match")))
        .bind(matched.arrange)
    )


def measure_lighting(image: bpy.types.Image, config: PyOpenColorIO.Config, /, *, working: WorkingSpace | str | None = None) -> Outcome[Option[LightingReading]]:
    """Measures the light in a picture, `NOTHING` where the picture holds none."""
    return read_image(image, config, working=working).bind(lambda file: Lighting().read(config, file.rgba(), working=file.colorspace))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["match_rig", "measure_lighting"]
