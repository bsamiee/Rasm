"""Darkroom controls for motion-compensated reconstruction of the Combined pass."""

from typing import Annotated, Final

import bpy

from rasm.blender.render.sessions.planning import FollowUp, FollowUpSettings, Pixels, TemporalPlane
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


def frame(planes: TemporalPlane, /) -> temporal.TemporalFrame:
    color, motion = planes
    return temporal.TemporalFrame(color=color, motion=motion)


def reconstructed(settings: TemporalDenoise, center: TemporalPlane, previous: TemporalPlane | None, following: TemporalPlane | None) -> Outcome[Pixels]:
    """Reconstructs the center frame with the selected scene settings."""
    parameters = temporal.TemporalDenoise(hue=settings.hue, saturation=settings.saturation, value=settings.value, max_weight=settings.max_weight, tolerance=settings.tolerance)
    return temporal.reconstruct(parameters, frame(center), previous=frame(previous) if previous is not None else None, following=frame(following) if following is not None else None)


# --- [COMPOSITION] ----------------------------------------------------------------------

temporal_denoise: Final = FollowUp(key="temporal_denoise", form=TemporalDenoise, blended=reconstructed)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["temporal_denoise"]
