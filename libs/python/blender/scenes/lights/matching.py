"""Rigs that follow the light in a picture."""

import bpy
import PyOpenColorIO

from rasm.image_data.images import read_image
from rasm.lighting_design.rigs.layouts import Matched
from rasm.lighting_design.rigs.placement import Rig
from rasm.rasters.analysis.lighting import Lighting
from rasm.rasters.color.processors import WorkingSpace
from rasm.records.faults import Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def match_rig(matched: Matched, reference: bpy.types.Image, /, *, working: WorkingSpace | str | None = None) -> Outcome[Rig]:
    """Returns the lamps and sky a matched rig takes from a picture, with a fault where the picture holds no light to read."""
    config = PyOpenColorIO.GetCurrentConfig()
    return (
        read_image(reference, config, working=working)
        .bind(lambda file: Lighting().read(config, file.rgba(), working=file.colorspace))
        .bind(lambda reading: reading.to_result_with(lambda: Fault.of(Reason.ABSENT, reference, member="light to match")))
        .bind(matched.arrange)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["match_rig"]
