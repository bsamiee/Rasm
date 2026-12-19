"""Darkroom controls for motion-compensated reconstruction of the Combined pass."""

from typing import Annotated, Final

import bpy
import numpy
from numpy.typing import NDArray

from rasm.blender.render.sessions.planning import FollowUp, FollowUpSettings
from rasm.imaging.analysis import temporal
from rasm.records.faults import Outcome

# --- [MODELS] ---------------------------------------------------------------------------

defaults: Final = temporal.TemporalDenoise()


class TemporalDenoise(FollowUpSettings):
    """Blender controls for perceptual thresholds and motion agreement."""

    hue: Annotated[float, bpy.props.FloatProperty(name="Hue Threshold", description="Hue distance zeroing neighbor weight", min=0.0, default=defaults.hue)]
    saturation: Annotated[float, bpy.props.FloatProperty(name="Saturation Threshold", description="Chroma distance zeroing neighbor weight", min=0.0, default=defaults.saturation)]
    value: Annotated[float, bpy.props.FloatProperty(name="Value Threshold", description="Value distance zeroing neighbor weight", min=0.0, default=defaults.value)]
    max_weight: Annotated[float, bpy.props.FloatProperty(name="Max Weight", description="Largest share per neighbor frame", min=0.0, max=1 / 3, default=defaults.max_weight)]
    tolerance: Annotated[float, bpy.props.FloatProperty(name="Motion Tolerance", description="Allowed reverse-motion error in pixels", min=0.0, default=defaults.tolerance)]


# --- [OPERATIONS] -----------------------------------------------------------------------


def reconstructed(settings: TemporalDenoise, center: temporal.TemporalFrame, previous: temporal.TemporalFrame | None, following: temporal.TemporalFrame | None) -> Outcome[NDArray[numpy.float32]]:
    """Reconstructs the center frame with the selected scene settings."""
    parameters = temporal.TemporalDenoise(hue=settings.hue, saturation=settings.saturation, value=settings.value, max_weight=settings.max_weight, tolerance=settings.tolerance)
    return temporal.reconstruct(parameters, center, previous=previous, following=following)


# --- [COMPOSITION] ----------------------------------------------------------------------

temporal_denoise: Final = FollowUp(key="temporal_denoise", form=TemporalDenoise, blended=reconstructed)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["temporal_denoise"]
