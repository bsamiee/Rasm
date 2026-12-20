"""Color spaces, white balance, curves and view transforms."""

from collections.abc import Mapping
from functools import partial
from typing import Annotated, Final, Literal

import bpy
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.rna.conditions import Setting
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.values import Value
from rasm.rasters.color.colorimetry import WhitePoint
from rasm.rasters.color.processors import WorkingSpace
from rasm.rasters.color.viewing import DisplayView
from rasm.records.fields import Name

# --- [TYPES] ---------------------------------------------------------------------------

type ColorSpace = Annotated[Name, Descriptor(root=bpy.types.ColorManagedInputColorspaceSettings, prop=bpy.types.ColorManagedInputColorspaceSettings.bl_rna.properties["name"])]
type EmulationMode = Literal["OFF", "AUTO"]


# --- [CONSTANTS] -----------------------------------------------------------------------

CONFIGURED: Final = Setting(
    descriptor=Descriptor(root=bpy.types.BlendData, owner=("colorspace",), prop=bpy.types.BlendFileColorspace.bl_rna.properties["is_missing_opencolorio_config"]), accepted=(False,)
)
EXPOSURE: Final = Descriptor.of(bpy.types.ColorManagedViewSettings, ("exposure",), bpy.types.FloatProperty).prop
NO_LOOK: Final[str] = "None"
TINT_PER_DUV: Final = 3000.0


# --- [OPERATIONS] ----------------------------------------------------------------------


def working_space() -> WorkingSpace:
    """Returns the blend file's working space, including its OCIO interop identifier."""
    colorspace = bpy.data.colorspace
    return WorkingSpace(name=colorspace.working_space, interop_id=colorspace.working_space_interop_id or None)


# --- [COLORS]


def white_of(temperature: float, tint: float) -> WhitePoint:
    """Maps Blender temperature and tint to a white point."""
    return WhitePoint(temperature=temperature, duv=tint / TINT_PER_DUV)


def tint_of(white: WhitePoint) -> float:
    """Returns the Blender tint of `white`."""
    return white.duv * TINT_PER_DUV


def sampled_curve_mapping(mapping: bpy.types.CurveMapping, *, samples: int = 1024) -> NDArray[numpy.float32]:
    """Samples Blender's RGB channels or a film-like master in normalized curve coordinates."""
    curves = tuple(mapping.curves)
    grid = numpy.linspace(0.0, 1.0, samples).tolist()
    master = partial(mapping.evaluate, curves[3]) if len(curves) > 3 else float
    table = (
        numpy.fromiter(map(master, grid), dtype=numpy.float32, count=samples)
        if mapping.tone == "FILMLIKE"
        else numpy.stack(
            tuple(numpy.fromiter((master(mapping.evaluate(curve, value)) for value in grid), dtype=numpy.float32, count=samples) for curve in (curves[:3] if len(curves) >= 3 else curves[:1] * 3)),
            axis=-1,
        )
    )
    table.setflags(write=False)
    return table


# --- [VIEWS]


def bare_view(holder: bpy.types.Scene | bpy.types.CompositorNodeConvertToDisplay | bpy.types.ImageFormatSettings) -> DisplayView:
    """Reads display and transform without sampling curves or white balance."""
    return DisplayView(display=holder.display_settings.display_device, view=holder.view_settings.view_transform)


def viewed(holder: bpy.types.Scene | bpy.types.CompositorNodeConvertToDisplay | bpy.types.ImageFormatSettings) -> DisplayView:
    """Reads the host owner's full OCIO view, including its white balance and curves."""
    settings = holder.view_settings
    white_balance = (
        catch(white_of, exception=msgspec.ValidationError)(settings.white_balance_temperature, settings.white_balance_tint).to_option().to_optional() if settings.use_white_balance else None
    )
    table, levels, preserves_hue = (
        (
            sampled_curve_mapping(curves),
            ((curves.black_level.r, curves.black_level.g, curves.black_level.b), (curves.white_level.r, curves.white_level.g, curves.white_level.b)),
            curves.tone == "FILMLIKE",
        )
        if settings.use_curve_mapping and (curves := settings.curve_mapping) is not None
        else (None, None, False)
    )
    return DisplayView(
        display=holder.display_settings.display_device,
        view=settings.view_transform,
        looks_override=None if settings.look == NO_LOOK else settings.look,
        exposure=settings.exposure,
        gamma=settings.gamma,
        white_balance=white_balance,
        curve_lut=table,
        curve_levels=levels,
        curve_preserves_hue=preserves_hue,
    )


def view_members(view: DisplayView, /, *, emulation: EmulationMode = "AUTO", tone: bool = True) -> Mapping[RnaPath, Value]:
    """Returns native view writes in host order. Set `tone=False` when exposure and gamma are applied by the graph."""
    white = view.white_balance
    viewing: dict[str, Value] = {
        "view_transform": view.view,
        "look": view.looks_override or NO_LOOK,
        **({"exposure": view.exposure, "gamma": view.gamma} if tone else {}),
        "use_curve_mapping": view.curve_lut is not None,
        "use_white_balance": white is not None,
        **({"white_balance_temperature": white.temperature, "white_balance_tint": tint_of(white)} if white is not None else {}),
    }
    return {("display_settings", "display_device"): view.display, ("display_settings", "emulation"): emulation, **{("view_settings", member): value for member, value in viewing.items()}}


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["CONFIGURED", "EXPOSURE", "NO_LOOK", "ColorSpace", "EmulationMode", "bare_view", "sampled_curve_mapping", "tint_of", "view_members", "viewed", "white_of", "working_space"]
